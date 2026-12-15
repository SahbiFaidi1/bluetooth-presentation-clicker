// Mac side of the Bluetooth clicker: a small menu-bar app ("Clicker Receiver").
//
// It starts at login, waits in the background for the Clicker iPhone app, and
// turns each button press into a slide change, video control, screen freeze, or
// a change to the Mac's volume or screen brightness.
//
// Build and install: ./build.sh  (creates ~/Applications/Clicker Receiver.app)
//
// Permissions it asks for once (System Settings > Privacy & Security):
//   Bluetooth         - to talk to the phone
//   Accessibility     - to send key presses
//   Screen Recording  - to freeze the big screen (falls back to black without it)

import AppKit
import ApplicationServices
import CoreBluetooth
import Foundation
import ScreenCaptureKit
import ServiceManagement

// Must match BluetoothClicker.swift in the iOS app.
let serviceUUID = CBUUID(string: "8B4F1A60-5C3E-4E8B-9D2A-6F1C0B7E3A01")
let commandUUID = CBUUID(string: "8B4F1A61-5C3E-4E8B-9D2A-6F1C0B7E3A01") // phone -> Mac
let statusUUID = CBUUID(string: "8B4F1A62-5C3E-4E8B-9D2A-6F1C0B7E3A01")  // Mac -> phone

// The first iPhone that connects is remembered; after that only it may control this Mac.
let trustFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".clicker-trusted-phone")

/// Also kept in ~/Library/Logs/Clicker Receiver.log (useful when something doesn't react).
let logFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/Clicker Receiver.log")

func log(_ s: String) {
    let t = DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .medium)
    let line = "[\(t)] \(s)\n"
    print(line, terminator: "")
    if let h = try? FileHandle(forWritingTo: logFile) {
        h.seekToEndOfFile()
        h.write(Data(line.utf8))
        try? h.close()
    } else {
        try? line.write(to: logFile, atomically: true, encoding: .utf8)
    }
}

// MARK: - Key presses

enum Key {
    static let right: CGKeyCode = 124, left: CGKeyCode = 123, home: CGKeyCode = 115,
               end: CGKeyCode = 119, escape: CGKeyCode = 53,
               k: CGKeyCode = 40, p: CGKeyCode = 35
}

func pressKey(_ key: CGKeyCode, flags: CGEventFlags = []) { press(key, flags: flags) }

func press(_ key: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }
}

/// The Mac's special keys (volume, brightness, play/pause), as on the keyboard's
/// top row. macOS reacts exactly as to the real keys, including its on-screen indicator.
enum SystemKey {
    static let soundUp = 0, soundDown = 1, brightnessUp = 2, brightnessDown = 3,
               mute = 7, play = 16 // NX_KEYTYPE_*
}

func pressSystemKey(_ key: Int) {
    for (state, flags) in [(0xA, 0xA00), (0xB, 0xB00)] { // key down, key up
        let e = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                   modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
                                   timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                   data1: (key << 16) | (state << 8), data2: -1)
        e?.cgEvent?.post(tap: .cghidEventTap)
    }
}

/// Menu-bar setting: show the macOS volume/brightness indicator (like pressing F12),
/// or change them silently so nothing pops up on the projector. On by default.
var showOnScreen: Bool {
    get { UserDefaults.standard.object(forKey: "showOnScreen") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "showOnScreen") }
}

var frontApp: NSRunningApplication? { NSWorkspace.shared.frontmostApplication }

// MARK: - Video: finds the on-screen player's own controls through accessibility

/// Works wherever the player is (YouTube in a browser or embedded in Slack/Teams, Vimeo,
/// Loom, QuickTime, VLC…) by pressing its own buttons and moving its own seek bar, the way
/// VoiceOver does. Never uses the media key, which can start the Music app instead.
/// Everything here runs on `Video.queue`, off the main thread.
final class Video {
    static let shared = Video()
    static let queue = DispatchQueue(label: "video")

    struct Position: Equatable { var current: Double; var duration: Double }

    private var pid: pid_t = 0
    private var bar: AXUIElement?
    private var lastSearch = Date.distantPast
    private var webAXEnabled = Set<pid_t>()

    private static func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private static func label(_ e: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
            .compactMap { attr(e, $0) as String? }.joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func has(_ pattern: String, _ s: String) -> Bool {
        s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "Play", "Pause (k)", "Pause keyboard shortcut k", "Play video"… (not "Playlist", "Playback speed")
    private static let playPattern = #"^(play|pause)\b"#
    private static let seekPattern = "seek|progress|timeline|scrub|time slider|video position|playback position"

    /// Searches the app's windows, front window first. Returns the play/pause button and seek bar.
    private func search(_ pid: pid_t) -> (button: AXUIElement?, bar: AXUIElement?) {
        let app = AXUIElementCreateApplication(pid)
        if !webAXEnabled.contains(pid) {
            // Electron apps (Slack, Teams…) and Chromium browsers only expose web content once asked.
            webAXEnabled.insert(pid)
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.4)
        }
        var button: AXUIElement?, bar: AXUIElement?
        var queue: [AXUIElement] = (Self.attr(app, kAXFocusedWindowAttribute).map { [$0 as AXUIElement] } ?? [])
            + (Self.attr(app, kAXWindowsAttribute) ?? [])
        var seen = 0
        let deadline = Date().addingTimeInterval(0.8)
        while !queue.isEmpty, seen < 20_000, Date() < deadline {
            let e = queue.removeFirst()
            seen += 1
            let role: String = Self.attr(e, kAXRoleAttribute) ?? ""
            if button == nil, role == kAXButtonRole || role == kAXCheckBoxRole, Self.has(Self.playPattern, Self.label(e)) {
                button = e
            }
            if bar == nil, role == kAXSliderRole, Self.has(Self.seekPattern, Self.label(e)), position(of: e) != nil {
                bar = e
            }
            if button != nil, bar != nil { break }
            queue += Self.attr(e, kAXChildrenAttribute) ?? []
        }
        return (button, bar)
    }

    private func position(of bar: AXUIElement) -> Position? {
        func num(_ n: String) -> Double? { (Self.attr(bar, n) as NSNumber?)?.doubleValue }
        guard let v = num(kAXValueAttribute), let max = num(kAXMaxValueAttribute) else { return nil }
        let min = num(kAXMinValueAttribute) ?? 0
        guard max > min else { return nil }
        return Position(current: v - min, duration: max - min)
    }

    /// The seek bar of the video in the app in front, searching again when needed
    /// (at most every few seconds unless `force`).
    private func currentBar(force: Bool) -> AXUIElement? {
        guard let app = frontApp, app.processIdentifier != getpid() else { return nil }
        let p = app.processIdentifier
        if p == pid, let bar, position(of: bar) != nil { return bar }
        if !force, p == pid, Date().timeIntervalSince(lastSearch) < 4 { return nil }
        pid = p
        lastSearch = Date()
        bar = search(p).bar
        return bar
    }

    /// Where the video in front is, for the phone's position slider (nil: no video found).
    func poll() -> Position? { currentBar(force: false).flatMap(position(of:)) }

    func playPause() -> String {
        guard let app = frontApp else { return "play/pause: no app in front" }
        let name = app.localizedName ?? "?"
        if app.bundleIdentifier == "com.apple.iWork.Keynote" {
            press(Key.k) // Keynote has no on-screen player during the slideshow; K pauses/resumes
            return "play/pause in Keynote (K)"
        }
        let found = search(app.processIdentifier)
        if found.bar != nil { pid = app.processIdentifier; bar = found.bar; lastSearch = Date() }
        if let b = found.button, AXUIElementPerformAction(b, kAXPressAction as CFString) == .success {
            return "play/pause in \(name) (\"\(Self.label(b))\")"
        }
        if app.bundleIdentifier == "com.microsoft.Powerpoint" {
            press(Key.p, flags: .maskControl) // PowerPoint for Mac media toggle (Ctrl+P)
            return "play/pause in PowerPoint (Ctrl+P)"
        }
        return "play/pause: no video player found in \(name), did nothing"
    }

    /// Start (0) / end (1) of the video, or any point in between. Nil when there's no video.
    func seek(toFraction f: Double) -> String? {
        guard let bar = currentBar(force: true), let pos = position(of: bar) else { return nil }
        return move(bar, to: max(0, min(1, f)) * pos.duration, from: pos)
    }

    /// Jump back or forward by some seconds.
    func skip(_ seconds: Double) -> String? {
        guard let bar = currentBar(force: true), let pos = position(of: bar) else { return nil }
        return move(bar, to: max(0, min(pos.duration, pos.current + seconds)), from: pos)
    }

    private func move(_ bar: AXUIElement, to target: Double, from pos: Position) -> String {
        let t = Int(target)
        let at = String(format: "%d:%02d", t / 60, t % 60)
        let tolerance = max(2, pos.duration * 0.01)

        // Players that accept a value directly (QuickTime, native sliders, HTML range inputs).
        var settable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &settable)
        if settable.boolValue {
            let min = (Self.attr(bar, kAXMinValueAttribute) as NSNumber?)?.doubleValue ?? 0
            AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, (target + min) as CFNumber)
            usleep(200_000)
            if let now = position(of: bar), abs(now.current - target) <= tolerance { return "video to \(at)" }
        }

        // Otherwise use the keyboard on the focused seek bar, like a keyboard user would:
        // Home/End, then arrow keys (YouTube: 5 s each; measured, not assumed).
        guard AXUIElementSetAttributeValue(bar, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            return "couldn't reach the video's seek bar"
        }
        usleep(60_000)
        if target <= 0.5 { press(Key.home); return "video to start" }
        if target >= pos.duration - 0.5 { press(Key.end); return "video to end" }

        // Measure one arrow step.
        let probeKey = pos.current < pos.duration - 30 ? Key.right : Key.left
        press(probeKey)
        usleep(200_000)
        guard let after = position(of: bar) else { return "video position unknown" }
        let step = abs(after.current - pos.current)
        guard step > 0.1 else { return "the video's seek bar didn't move" }

        // Start from wherever is closest: here, the start (Home) or the end (End).
        var from = after.current
        if target < abs(target - from) { press(Key.home); from = 0; usleep(80_000) }
        if pos.duration - target < abs(target - from) { press(Key.end); from = pos.duration; usleep(80_000) }
        let n = Int(((target - from) / step).rounded())
        for _ in 0..<min(abs(n), 600) {
            press(n > 0 ? Key.right : Key.left)
            usleep(6_000)
        }
        return "video to ~\(at)"
    }
}

/// Start/end of the video if one is on screen, otherwise first/last slide.
func jump(toEnd: Bool) -> String {
    let what = toEnd ? "end" : "start"
    guard let app = frontApp else { return "\(what): no app in front" }
    let name = app.localizedName ?? "?"
    if app.bundleIdentifier == "com.apple.QuickTimePlayerX" {
        press(toEnd ? Key.right : Key.left, flags: .maskAlternate) // QuickTime: Option+←/→
        return "\(what) of video in QuickTime (Option+arrow)"
    }
    if app.bundleIdentifier != "com.apple.iWork.Keynote", let r = Video.shared.seek(toFraction: toEnd ? 1 : 0) {
        return "\(r) in \(name)"
    }
    press(toEnd ? Key.end : Key.home) // Keynote, PowerPoint, Google Slides: first/last slide
    return "\(what) in \(name) (\(toEnd ? "End" : "Home"))"
}

// MARK: - Zoom: a live, magnified view of the audience screen

/// Shows a zoomed-in live picture of the big screen on top of it (works in any app,
/// including Keynote/PowerPoint slideshows). Needs Screen Recording, like Freeze.
final class Zoomer: NSObject, SCStreamOutput {
    private(set) var level: CGFloat = 1
    private var center = CGPoint(x: 0.5, y: 0.5) // 0…1, from the top-left of the screen
    private var stream: SCStream?
    private var window: NSWindow?
    private var picture: CALayer?
    var onChange: (() -> Void)?

    func zoom(by factor: CGFloat) {
        let new = max(1, min(5, (level * factor * 10).rounded() / 10))
        if new <= 1 { stop(); return }
        if stream == nil { start(at: new) } else { level = new; apply() }
        onChange?()
    }

    /// Moves the zoomed area by a finger drag on the phone (points).
    func pan(dx: CGFloat, dy: CGFloat) {
        guard level > 1 else { return }
        center.x += dx / 300 / level
        center.y += dy / 300 / level
        apply()
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        window?.orderOut(nil)
        window = nil
        picture = nil
        level = 1
        onChange?()
    }

    private func start(at newLevel: CGFloat) {
        guard let id = Displays.audience.first,
              let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { return }
        level = newLevel
        // Start where the mouse pointer is, if it's on that screen.
        let m = NSEvent.mouseLocation, f = screen.frame
        center = f.contains(m) ? CGPoint(x: (m.x - f.minX) / f.width, y: 1 - (m.y - f.minY) / f.height)
                               : CGPoint(x: 0.5, y: 0.5)

        let w = NSPanel(contentRect: f, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.backgroundColor = .black
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.ignoresMouseEvents = true
        w.hidesOnDeactivate = false
        let view = NSView(frame: NSRect(origin: .zero, size: f.size))
        view.wantsLayer = true
        let layer = CALayer()
        layer.frame = view.bounds
        layer.contentsGravity = .resize
        layer.actions = ["contents": NSNull(), "contentsRect": NSNull()] // no animation, it's live video
        view.layer?.addSublayer(layer)
        w.contentView = view
        window = w
        picture = layer
        apply()

        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == id }) else { return }
                let me = content.applications.filter { $0.processID == getpid() } // don't film our own zoom window
                let cfg = SCStreamConfiguration()
                cfg.width = Int(f.width * screen.backingScaleFactor)
                cfg.height = Int(f.height * screen.backingScaleFactor)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                cfg.queueDepth = 4
                cfg.showsCursor = false
                let s = SCStream(filter: SCContentFilter(display: display, excludingApplications: me, exceptingWindows: []),
                                 configuration: cfg, delegate: nil)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
                try await s.startCapture()
                guard self.window === w else { s.stopCapture { _ in }; return } // stopped meanwhile
                self.stream = s
                w.orderFrontRegardless()
            } catch {
                log("Zoom needs Screen Recording permission: \(error.localizedDescription)")
                self.stop()
            }
        }
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        picture?.contents = surface
    }

    /// Crops the live picture to the zoomed area.
    private func apply() {
        let size = 1 / level
        center.x = max(size / 2, min(1 - size / 2, center.x))
        center.y = max(size / 2, min(1 - size / 2, center.y))
        // Layer content coordinates start at the bottom-left.
        picture?.contentsRect = CGRect(x: center.x - size / 2, y: 1 - center.y - size / 2, width: size, height: size)
    }
}

// MARK: - Mac volume (AppleScript: silent, no on-screen volume overlay)

@discardableResult
func appleScript(_ source: String) -> NSAppleEventDescriptor? {
    var err: NSDictionary?
    let r = NSAppleScript(source: source)?.executeAndReturnError(&err)
    if let err { log("AppleScript error: \(err)") }
    return r
}

/// Current output volume 0–100 and mute state.
func volumeState() -> (level: Int, muted: Bool) {
    let level = appleScript("output volume of (get volume settings)")?.int32Value ?? 0
    let muted = appleScript("output muted of (get volume settings)")?.booleanValue ?? false
    return (Int(level), muted)
}

func changeVolume(by delta: Int) {
    let v = max(0, min(100, volumeState().level + delta))
    appleScript("set volume output volume \(v) without output muted")
}

func toggleMute() {
    appleScript("set volume output muted (not (output muted of (get volume settings)))")
}

// MARK: - Screen brightness (built-in display; silent, no on-screen overlay)

enum Brightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn = dlsym(lib, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
    private static let setFn = dlsym(lib, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: Set.self) }

    /// The Mac's own screen. External monitors and projectors can't be dimmed this way.
    private static var builtIn: CGDirectDisplayID? {
        Displays.online.first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// 0–100, or nil when there's no built-in screen (e.g. lid closed).
    static func get() -> Int? {
        guard let d = builtIn, let getFn else { return nil }
        var b: Float = 0
        return getFn(d, &b) == 0 ? Int((b * 100).rounded()) : nil
    }

    static func change(by delta: Int) {
        guard let d = builtIn, let setFn, let now = get() else { return }
        _ = setFn(d, Float(max(0, min(100, now + delta))) / 100)
    }
}

// MARK: - Freeze the big screen

enum Displays {
    static var online: [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }

    /// What the audience sees. With a separate projector/TV, only that screen, so the
    /// laptop stays live for the presenter. With one screen or mirroring (e.g. sharing
    /// the screen in a call), the whole screen.
    static var audience: [CGDirectDisplayID] {
        let active = NSScreen.screens.compactMap(\.displayID)
        let external = active.filter { CGDisplayIsBuiltin($0) == 0 }
        let mirrored = active.contains { CGDisplayIsInMirrorSet($0) != 0 }
        return (!external.isEmpty && external.count < active.count && !mirrored) ? external : active
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}

/// Covers the audience screens with a still image of what they showed at that moment.
/// The windows never take focus, so the presentation keeps working underneath.
final class Freezer {
    private var windows: [NSWindow] = []
    var isOn: Bool { !windows.isEmpty }

    func toggle(done: @escaping () -> Void) {
        if isOn { unfreeze(); done() } else { freeze(done: done) }
    }

    func freeze(done: @escaping () -> Void) {
        let targets = Displays.audience
        Task { @MainActor in
            let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            for id in targets {
                guard let screen = NSScreen.screens.first(where: { $0.displayID == id }) else { continue }
                var still: CGImage?
                if let display = content?.displays.first(where: { $0.displayID == id }) {
                    let cfg = SCStreamConfiguration()
                    cfg.width = Int(screen.frame.width * screen.backingScaleFactor)
                    cfg.height = Int(screen.frame.height * screen.backingScaleFactor)
                    cfg.showsCursor = false
                    still = try? await SCScreenshotManager.captureImage(
                        contentFilter: SCContentFilter(display: display, excludingWindows: []),
                        configuration: cfg)
                }
                if still == nil { log("Couldn't capture the screen (Screen Recording permission?), showing black instead.") }
                self.windows.append(Self.cover(screen, with: still))
            }
            done()
        }
    }

    func unfreeze() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
    }

    private static func cover(_ screen: NSScreen, with image: CGImage?) -> NSWindow {
        let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.backgroundColor = .black
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        w.ignoresMouseEvents = true
        w.hidesOnDeactivate = false
        if let image {
            let view = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.image = NSImage(cgImage: image, size: screen.frame.size)
            view.imageScaling = .scaleAxesIndependently
            w.contentView = view
        }
        w.setFrame(screen.frame, display: true)
        w.orderFrontRegardless()
        return w
    }
}

// MARK: - Bluetooth

final class Receiver: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var phone: CBPeripheral?
    private var status: CBCharacteristic?
    private var trusted: UUID?
    let freezer = Freezer()
    let zoomer = Zoomer()
    /// The video in front, if any (for the phone's position slider).
    private var video: Video.Position?
    private var pollTimer: Timer?

    /// Shown in the menu bar.
    private(set) var stateText = "Starting…" { didSet { onChange?() } }
    private(set) var connected = false { didSet { onChange?() } }
    var onChange: (() -> Void)?

    override init() {
        super.init()
        if let s = try? String(contentsOf: trustFile, encoding: .utf8) {
            trusted = UUID(uuidString: s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func forgetPhone() {
        try? FileManager.default.removeItem(at: trustFile)
        trusted = nil
        if let phone { central.cancelPeripheralConnection(phone) }
        phone = nil
        central.stopScan()
        findPhone()
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn: findPhone()
        case .unauthorized: stateText = "Allow Bluetooth in System Settings"
        case .poweredOff: stateText = "Bluetooth is off"
        case .unsupported: stateText = "Bluetooth LE not supported"
        default: break
        }
        log(stateText)
    }

    private func findPhone() {
        if let id = trusted, let p = central.retrievePeripherals(withIdentifiers: [id]).first {
            stateText = "Waiting for your iPhone"
            connect(p)
        } else {
            stateText = "Looking for an iPhone with Clicker"
            central.scanForPeripherals(withServices: [serviceUUID])
        }
        log(stateText)
    }

    private func connect(_ p: CBPeripheral) {
        phone = p
        p.delegate = self
        central.connect(p) // stays pending until the phone is in range, no timeout
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        if let id = trusted, p.identifier != id { return } // someone else's phone
        c.stopScan()
        connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        log("Connected to \(p.name ?? "iPhone"). Setting up…")
        p.discoverServices([serviceUUID])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("Couldn't connect: \(error?.localizedDescription ?? "unknown error"). Retrying…")
        phone = nil
        findPhone()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        log("iPhone disconnected. Reconnecting when it's back…")
        zoomer.stop()
        status = nil
        connected = false
        stateText = "Waiting for your iPhone"
        if phone === p { connect(p) } // auto-reconnect (not after "Forget")
    }

    /// The Clicker app on the phone was closed or restarted while the Bluetooth link stayed
    /// up: its service went away (and comes back). Set it up again.
    func peripheral(_ p: CBPeripheral, didModifyServices invalidated: [CBService]) {
        guard invalidated.contains(where: { $0.uuid == serviceUUID }) else { return }
        log("Clicker app on the iPhone restarted. Reconnecting…")
        status = nil
        connected = false
        stateText = "Waiting for your iPhone"
        p.discoverServices([serviceUUID])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = p.services?.first(where: { $0.uuid == serviceUUID }) else { return }
        p.discoverCharacteristics([commandUUID, statusUUID], for: s)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        status = s.characteristics?.first(where: { $0.uuid == statusUUID })
        guard let ch = s.characteristics?.first(where: { $0.uuid == commandUUID }) else { return }
        // The characteristic requires encryption, so this read makes the devices pair
        // the first time (both show a pairing prompt). Pairing keeps the iPhone's
        // identity stable, which the trust check above relies on.
        p.readValue(for: ch)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let error {
            log("Pairing/read failed: \(error.localizedDescription)")
            central.cancelPeripheralConnection(p)
            return
        }
        if !ch.isNotifying {
            // Answer to the read above: we're paired, now listen for presses.
            if trusted == nil {
                trusted = p.identifier
                try? p.identifier.uuidString.write(to: trustFile, atomically: true, encoding: .utf8)
                log("Paired. This Mac will only accept this iPhone from now on.")
            }
            p.setNotifyValue(true, for: ch)
            return
        }
        guard let data = ch.value, !data.isEmpty else { return }
        handle(data, from: p)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard ch.isNotifying else { return }
        connected = true
        stateText = "Connected to \(p.name ?? "iPhone")"
        log("Ready.")
        sendStatus(to: p)
        startPolling(p)
        zoomer.onChange = { [weak self, weak p] in if let self, let p, self.connected { self.sendStatus(to: p) } }
    }

    private func handle(_ data: Data, from p: CBPeripheral) {
        let command = data[data.startIndex]
        let arg = Array(data.dropFirst())
        let name: String
        switch command {
        case 1: press(Key.right); name = "next"
        case 2: press(Key.left); name = "back"
        case 3:
            freezer.toggle { [weak self] in
                log(self?.freezer.isOn == true ? "→ freeze" : "→ unfreeze")
                self?.sendStatus(to: p)
            }
            return
        case 4: name = jump(toEnd: false)
        case 5: name = jump(toEnd: true)
        case 6: press(Key.escape); name = "exit"
        case 7, 13, 14, 15:
            // Video: searching the screen takes a moment, so off the main thread.
            Video.queue.async { [weak self] in
                let r: String
                switch command {
                case 7: r = Video.shared.playPause()
                case 13 where arg.count >= 2:
                    r = Video.shared.seek(toFraction: Double(Int(arg[0]) << 8 | Int(arg[1])) / 1000) ?? "seek: no video found"
                case 14: r = Video.shared.skip(-10) ?? "back 10 s: no video found"
                case 15: r = Video.shared.skip(10) ?? "forward 10 s: no video found"
                default: return
                }
                let pos = Video.shared.poll()
                DispatchQueue.main.async {
                    log("→ \(r)")
                    self?.video = pos
                    self?.sendStatus(to: p)
                }
            }
            return
        case 16: zoomer.zoom(by: 1.25); name = "zoom in (\(zoomer.level)×)"
        case 17: zoomer.zoom(by: 0.8); name = "zoom out (\(zoomer.level)×)"
        case 18: zoomer.stop(); name = "zoom off"
        case 19 where arg.count >= 2:
            zoomer.pan(dx: CGFloat(Int8(bitPattern: arg[0])), dy: CGFloat(Int8(bitPattern: arg[1])))
            return // too frequent to log
        case 8...12:
            adjustSound(command)
            // The system applies key presses a moment later; report the new levels after that.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                let v = volumeState()
                log("→ \(["volume up", "volume down", "mute on/off", "brightness up", "brightness down"][Int(command) - 8]): "
                    + "volume \(v.muted ? "muted" : "\(v.level)%"), brightness \(Brightness.get().map { "\($0)%" } ?? "n/a")")
                self?.sendStatus(to: p)
            }
            return
        default: return
        }
        log("→ \(name)")
        sendStatus(to: p)
    }

    /// Volume and brightness: with the on-screen indicator (real keys) or silently.
    private func adjustSound(_ command: UInt8) {
        if showOnScreen {
            pressSystemKey([SystemKey.soundUp, SystemKey.soundDown, SystemKey.mute,
                            SystemKey.brightnessUp, SystemKey.brightnessDown][Int(command) - 8])
            return
        }
        switch command {
        case 8: changeVolume(by: 6)
        case 9: changeVolume(by: -6)
        case 10: toggleMute()
        case 11: Brightness.change(by: 10)
        default: Brightness.change(by: -10)
        }
    }

    func toggleFreezeFromMenu() {
        freezer.toggle { [weak self] in
            if let self, let p = self.phone, self.connected { self.sendStatus(to: p) }
        }
    }

    /// Tells the phone the Mac's state:
    /// [volume 0–100, muted 0/1, brightness 0–100 (255 = not available), frozen 0/1,
    ///  zoom ×10 (10 = off), video found 0/1, position s (2 bytes), duration s (2 bytes)].
    private func sendStatus(to p: CBPeripheral) {
        guard let status else { return }
        let v = volumeState()
        let b = Brightness.get().map(UInt8.init) ?? 255
        let cur = UInt16(clamping: Int(video?.current ?? 0)), dur = UInt16(clamping: Int(video?.duration ?? 0))
        p.writeValue(Data([UInt8(v.level), v.muted ? 1 : 0, b, freezer.isOn ? 1 : 0,
                           UInt8(clamping: Int((zoomer.level * 10).rounded())), video == nil ? 0 : 1,
                           UInt8(cur >> 8), UInt8(cur & 0xFF), UInt8(dur >> 8), UInt8(dur & 0xFF)]),
                     for: status, type: .withoutResponse)
    }

    /// Keeps the phone's video position slider up to date while connected.
    private func startPolling(_ p: CBPeripheral) {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.connected, !self.busyPolling else { return }
            self.busyPolling = true
            Video.queue.async {
                let pos = Video.shared.poll()
                DispatchQueue.main.async {
                    self.busyPolling = false
                    if pos != self.video { self.video = pos; self.sendStatus(to: p) }
                }
            }
        }
    }
    private var busyPolling = false
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let receiver = Receiver()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        item.menu = menu
        receiver.onChange = { [weak self] in self?.updateIcon() }
        updateIcon()

        // Opened by hand, not at login (the menu has a switch for that). Undo the old default once.
        if !UserDefaults.standard.bool(forKey: "loginDefaultRemoved") {
            try? SMAppService.mainApp.unregister()
            UserDefaults.standard.set(true, forKey: "loginDefaultRemoved")
        }

        // Ask for the permissions up front, so nothing fails mid-talk.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

        log("Started. Accessibility: \(AXIsProcessTrusted() ? "allowed" : "NOT allowed"), "
            + "Screen Recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "NOT allowed"), "
            + "start at login: \(SMAppService.mainApp.status == .enabled ? "on" : "off")")
    }

    private func updateIcon() {
        let name = receiver.connected ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Clicker")
        item.button?.appearsDisabled = !receiver.connected
    }

    // Rebuilt every time it opens, so it always shows the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = NSMenuItem(title: receiver.stateText, action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())

        let freeze = NSMenuItem(title: receiver.freezer.isOn ? "Unfreeze screen" : "Freeze screen",
                                action: #selector(toggleFreeze), keyEquivalent: "")
        freeze.target = self
        menu.addItem(freeze)

        let hud = NSMenuItem(title: "Show volume & brightness on screen", action: #selector(toggleHUD), keyEquivalent: "")
        hud.target = self
        hud.state = showOnScreen ? .on : .off
        menu.addItem(hud)

        let login = NSMenuItem(title: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let forget = NSMenuItem(title: "Forget paired iPhone", action: #selector(forget), keyEquivalent: "")
        forget.target = self
        menu.addItem(forget)

        if !AXIsProcessTrusted() {
            let ax = NSMenuItem(title: "⚠️ Allow Accessibility…", action: #selector(openAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Clicker Receiver", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc private func toggleFreeze() { receiver.toggleFreezeFromMenu() }
    @objc private func forget() { receiver.forgetPhone() }
    @objc private func toggleHUD() { showOnScreen.toggle() }

    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// MARK: - main

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
let delegate = AppDelegate()
app.delegate = delegate
app.run()
