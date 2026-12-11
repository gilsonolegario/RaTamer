import Foundation
import CoreGraphics
import Carbon
import ApplicationServices
import os

public protocol EventPoster {
    func postKey(_ keyCode: UInt16, down: Bool, flags: CGEventFlags)
    func postMouseClick(button: UInt8)
}

public protocol ShortcutRunner {
    func run(_ name: String) throws
}

public struct ProcessShortcutRunner: ShortcutRunner {
    public init() {}

    public func run(_ name: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["run", name]
        try process.run()
        guard process.waitUntilExit(timeout: 30) else {
            throw ActionError.shortcutFailed(name)
        }
        guard process.terminationStatus == 0 else {
            throw ActionError.shortcutFailed(name)
        }
    }
}

private extension Process {
    /// Waits for the process to exit, killing it after `timeout` seconds so a
    /// hung osascript/shortcuts call can never freeze the button loop.
    func waitUntilExit(timeout: TimeInterval) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        terminationHandler = { _ in semaphore.signal() }
        let result = semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            terminate()
            return false
        }
        return true
    }
}

public final class CGEventPoster: EventPoster {
    private static let log = Logger(subsystem: "com.rattamer", category: "engine")

    /// Injectable trust check so tests can simulate a missing Accessibility grant.
    public var isAccessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }

    /// Injectable frontmost-app check so the app can avoid dumping synthesized
    /// events into a terminal (where they land as text/commands in tmux).
    public var isFrontmostTerminal: () -> Bool = { false }

    private let countLock = NSLock()
    private var _blockedPostCount = 0
    private var _terminalBlockedPostCount = 0

    /// Number of synthesized events suppressed because Accessibility is missing.
    public var blockedPostCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return _blockedPostCount
    }

    /// Number of synthesized events suppressed because a terminal is frontmost.
    public var terminalBlockedPostCount: Int {
        countLock.lock()
        defer { countLock.unlock() }
        return _terminalBlockedPostCount
    }

    private static let axLog = RateLimitedLogger(interval: 5.0)

    public init() {}

    private func guardAccessibility() -> Bool {
        guard isAccessibilityTrusted() else {
            countLock.lock()
            _blockedPostCount += 1
            let count = _blockedPostCount
            countLock.unlock()
            if Self.axLog.shouldLog() {
                Self.log.error(
                    "Accessibility not granted — suppressing synthesized events (blocked=\(count, privacy: .public))"
                )
            }
            return false
        }
        return true
    }

    private func guardNotTerminal() -> Bool {
        guard !isFrontmostTerminal() else {
            countLock.lock()
            _terminalBlockedPostCount += 1
            let count = _terminalBlockedPostCount
            countLock.unlock()
            Self.log.info("terminal frontmost — suppressing synthesized event (blocked=\(count, privacy: .public))")
            return false
        }
        return true
    }

    public func postKey(_ keyCode: UInt16, down: Bool, flags: CGEventFlags) {
        guard guardAccessibility(), guardNotTerminal() else { return }
        if down {
            for (flag, code) in Self.modifierKeys where flags.contains(flag) {
                postRaw(code, down: true)
                usleep(15_000)
            }
            postRaw(keyCode, down: true, flags: flags)
        } else {
            postRaw(keyCode, down: false, flags: flags)
            for (flag, code) in Self.modifierKeys where flags.contains(flag) {
                postRaw(code, down: false)
            }
        }
    }

    private static let modifierKeys: [(CGEventFlags, UInt16)] = [
        (.maskControl, 0x3B),
        (.maskShift, 0x38),
        (.maskCommand, 0x37),
        (.maskAlternate, 0x3A),
    ]

    private func postRaw(_ keyCode: UInt16, down: Bool, flags: CGEventFlags = []) {
        guard let event = CGEvent(
            keyboardEventSource: nil, virtualKey: keyCode, keyDown: down
        ) else { return }
        event.flags = flags
        Self.log.info("post keyCode=0x\(String(keyCode, radix: 16, uppercase: true), privacy: .public) down=\(down ? 1 : 0, privacy: .public) flags=\(flags.rawValue, privacy: .public)")
        event.post(tap: .cghidEventTap)
    }

    public func postMouseClick(button: UInt8) {
        guard guardAccessibility(), guardNotTerminal() else { return }
        let location = CGEvent(source: nil)?.location ?? .zero
        let down = CGEvent(
            mouseEventSource: nil, mouseType: .otherMouseDown,
            mouseCursorPosition: location, mouseButton: .left
        )
        let up = CGEvent(
            mouseEventSource: nil, mouseType: .otherMouseUp,
            mouseCursorPosition: location, mouseButton: .left
        )
        for event in [down, up] {
            event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            event?.post(tap: .cghidEventTap)
        }
    }
}

public enum ActionError: Error {
    case unsupportedKey
    case shortcutFailed(String)
}

public final class ActionEngine {
    private static let log = Logger(subsystem: "com.rattamer", category: "engine")
    private static let volumeLog = RateLimitedLogger(interval: 5.0)
    private let poster: EventPoster
    private let volume: VolumeControlling
    private let mediaKeys: MediaKeyPosting
    private let shortcutRunner: ShortcutRunner

    /// Injectable frontmost-app check so system key codes (sent to the
    /// frontmost app via synthesized events) are not dumped into a terminal.
    public var isFrontmostTerminal: () -> Bool = { false }

    public init(poster: EventPoster,
                volume: VolumeControlling = VolumeController(),
                mediaKeys: MediaKeyPosting = SystemMediaKeySender(),
                shortcutRunner: ShortcutRunner = ProcessShortcutRunner()) {
        self.poster = poster
        self.volume = volume
        self.mediaKeys = mediaKeys
        self.shortcutRunner = shortcutRunner
    }

    public func execute(_ action: ButtonAction) throws {
        switch action {
        case .shortcut(let key, let modifiers):
            guard let keyCode = ActionEngine.keyCode(for: key) else {
                Self.log.info("shortcut key \(key, privacy: .public) unsupported")
                throw ActionError.unsupportedKey
            }
            let flags = ActionEngine.flags(for: modifiers)
            Self.log.info("shortcut key=\(key, privacy: .public) keyCode=0x\(String(format: "%02X", keyCode), privacy: .public) modifiers=\(String(describing: modifiers), privacy: .public)")
            poster.postKey(keyCode, down: true, flags: flags)
            poster.postKey(keyCode, down: false, flags: flags)
        case .runShortcut(let name):
            Self.log.info("run shortcut name=\(name, privacy: .public)")
            try shortcutRunner.run(name)
        case .system(let name):
            executeSystemAction(name)
        case .click(let button):
            poster.postMouseClick(button: button)
        case .gesture, .disabled, .cycleDPI:
            break
        }
    }

    private func executeSystemAction(_ name: String) {
        Self.log.info("system action=\(name, privacy: .public)")
        switch name {
        case "missionControl":
            systemKey(0x7E, [.maskControl])           // Ctrl+Up
        case "appExpose":
            systemKey(0x7D, [.maskControl])           // Ctrl+Down
        case "previousSpace":
            systemKey(0x7B, [.maskControl])           // Ctrl+Left
        case "nextSpace":
            systemKey(0x7C, [.maskControl])           // Ctrl+Right
        case "showDesktop":
            systemKey(0x67, [])                       // F11
        case "spotlight":
            systemKey(0x31, [.maskCommand])           // Cmd+Space
        case "lockScreen":
            systemKey(0x0C, [.maskControl, .maskCommand]) // Ctrl+Cmd+Q
        case "volumeUp":
            applyVolume(.increase(.normal))
        case "volumeDown":
            applyVolume(.decrease(.normal))
        case "volumeUpSmall":
            applyVolume(.increase(.small))
        case "volumeDownSmall":
            applyVolume(.decrease(.small))
        case "volumeMute":
            applyVolume(.mute)
        case "launchpad":
            // Launchpad no longer exists on current macOS (revisited on 27.x:
            // `/System/Applications/Launchpad.app` is gone). Keep the catalog
            // entry so saved configs still load, but never spawn a child
            // process for it — spawning osascript was what made macOS render a
            // transient Dock tile for this menu-bar-only app.
            Self.log.info("system action=launchpad unavailable on this macOS version — ignored")
        default:
            break
        }
    }

    private func applyVolume(_ adjustment: VolumeAdjustment) {
        do {
            try volume.apply(adjustment)
        } catch let error as VolumeController.Unavailable {
            // The device has no volume of its own — HDMI displays report it as
            // fixed. Hand the intent to the system volume keys so software
            // volume for that device (a Core Audio tap, or macOS) applies it.
            _ = error
            Self.log.info("volume action=\(String(describing: adjustment), privacy: .public) delegated to media key")
            mediaKeys.post(MediaKey(adjustment))
        } catch {
            if Self.volumeLog.shouldLog() {
                Self.log.error("volume action=\(String(describing: adjustment), privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func systemKey(_ keyCode: UInt16, _ flags: CGEventFlags) {
        guard !isFrontmostTerminal() else {
            Self.log.info("systemKey code=\(keyCode, privacy: .public) suppressed — terminal frontmost")
            return
        }
        Self.log.info("systemKey code=\(keyCode, privacy: .public)")
        // Same synthesized key events the `.shortcut` path already posts via
        // the HID tap — no System Events / osascript child process involved.
        poster.postKey(keyCode, down: true, flags: flags)
        poster.postKey(keyCode, down: false, flags: flags)
    }

    public static func keyCode(for character: String) -> UInt16? {
        let lower = character.lowercased()
        if lower.count == 1 {
            if let code = layoutCode(for: lower) {
                return code
            }
        }
        return staticKeyCode(for: lower)
    }

    // Character → virtual key code map for the current keyboard layout.
    //
    // TIS/HIToolbox input-source calls must run on the main thread only — they
    // assert on it, which crashed the button loop — and `DispatchQueue.main.sync`
    // from the button loop can deadlock when the main thread is busy. So the map
    // is built entirely on the main thread and the hot path only reads this cache,
    // never blocking on main. Layout switches invalidate it via the TIS
    // notification; the map is rebuilt on the next lookup.
    internal static var layoutCache: [String: UInt16]?
    private static let layoutLock = NSLock()
    private static var layoutRefillQueued = false
    private static var layoutChangeObserverToken: NSObjectProtocol?

    /// Pre-computes the character → key code map for the current layout. Call on
    /// the main thread (e.g. after the engine connects) so the button loop never
    /// falls back to the static map on its first press.
    public static func warmKeyCodeCache() {
        layoutLock.lock()
        if layoutChangeObserverToken == nil {
            layoutChangeObserverToken = DistributedNotificationCenter.default()
                .addObserver(forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                             object: nil, queue: .main) { _ in
                    ActionEngine.handleKeyboardLayoutChanged()
                }
        }
        layoutLock.unlock()
        requestLayoutRefill()
    }

    /// Removes the layout-change observer. Idempotent; call when tearing the
    /// engine down so the notification can never outlive its target.
    public static func shutdown() {
        layoutLock.lock()
        if let token = layoutChangeObserverToken {
            DistributedNotificationCenter.default().removeObserver(token)
            layoutChangeObserverToken = nil
        }
        layoutLock.unlock()
    }

    /// Invalidates the cached layout map. Called when the keyboard layout
    /// changes; the map is rebuilt on the next lookup.
    static func handleKeyboardLayoutChanged() {
        layoutLock.lock()
        layoutCache = nil
        layoutLock.unlock()
    }

    private static func layoutCode(for character: String) -> UInt16? {
        layoutLock.lock()
        let cached = layoutCache?[character]
        layoutLock.unlock()
        if let cached { return cached }
        requestLayoutRefill()
        if Thread.isMainThread {
            layoutLock.lock()
            let fresh = layoutCache?[character]
            layoutLock.unlock()
            return fresh
        }
        return nil
    }

    private static func requestLayoutRefill() {
        layoutLock.lock()
        guard !layoutRefillQueued else {
            layoutLock.unlock()
            return
        }
        layoutRefillQueued = true
        layoutLock.unlock()
        let refill = {
            refillLayoutCache()
            layoutLock.lock()
            layoutRefillQueued = false
            layoutLock.unlock()
        }
        if Thread.isMainThread {
            refill()
        } else {
            DispatchQueue.main.async(execute: refill)
        }
    }

    /// Builds the full character → key code map for the current keyboard layout.
    /// Must be called on the main thread only.
    private static func refillLayoutCache() {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        guard let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return }
        let cfData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        let data = cfData as Data
        let layoutPtr = (data as NSData).bytes.assumingMemoryBound(to: UCKeyboardLayout.self)
        var codes: [String: UInt16] = [:]
        for vk in UInt16(0)...127 {
            var dead: UInt32 = 0
            var outLen = 0
            var out = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(layoutPtr, vk, 0, 0,
                                        UInt32(kUCKeyTranslateNoDeadKeysBit), 0,
                                        &dead, 8, &outLen, &out)
            guard status == noErr, outLen == 1 else { continue }
            let chars = String(utf16CodeUnits: out, count: Int(outLen))
            guard chars.count == 1 else { continue }
            let key = chars.lowercased()
            if codes[key] == nil { codes[key] = vk }
        }
        layoutLock.lock()
        layoutCache = codes
        layoutLock.unlock()
    }

    public static func staticKeyCode(for character: String) -> UInt16? {
        let lower = character.lowercased()
        switch lower {
        case "a": return 0x00
        case "s": return 0x01
        case "d": return 0x02
        case "f": return 0x03
        case "h": return 0x04
        case "g": return 0x05
        case "z": return 0x06
        case "x": return 0x07
        case "c": return 0x08
        case "v": return 0x09
        case "b": return 0x0B
        case "q": return 0x0C
        case "w": return 0x0D
        case "e": return 0x0E
        case "r": return 0x0F
        case "y": return 0x10
        case "t": return 0x11
        case "1": return 0x12
        case "2": return 0x13
        case "3": return 0x14
        case "4": return 0x15
        case "6": return 0x16
        case "5": return 0x17
        case "=": return 0x18
        case "9": return 0x19
        case "7": return 0x1A
        case "-": return 0x1B
        case "8": return 0x1C
        case "0": return 0x1D
        case "]": return 0x1E
        case "o": return 0x1F
        case "u": return 0x20
        case "[": return 0x21
        case "i": return 0x22
        case "p": return 0x23
        case "l": return 0x25
        case "j": return 0x26
        case "'": return 0x27
        case "k": return 0x28
        case ";": return 0x29
        case "\\": return 0x2A
        case ",": return 0x2B
        case "/": return 0x2C
        case "n": return 0x2D
        case "m": return 0x2E
        case ".": return 0x2F
        case "tab": return 0x30
        case "space": return 0x31
        case "return", "enter": return 0x24
        case "escape", "esc": return 0x35
        case "delete": return 0x33
        case "up": return 0x7E
        case "down": return 0x7D
        case "left": return 0x7B
        case "right": return 0x7C
        case "f1": return 0x7A
        case "f2": return 0x78
        case "f3": return 0x63
        case "f4": return 0x76
        case "f5": return 0x60
        case "f6": return 0x61
        case "f7": return 0x62
        case "f8": return 0x64
        case "f9": return 0x65
        case "f10": return 0x6D
        case "f11": return 0x67
        case "f12": return 0x6F
        case "home": return 0x73
        case "end": return 0x77
        case "pageup": return 0x74
        case "pagedown": return 0x79
        case "deleteForward": return 0x75
        default: return nil
        }
    }

    public static func keyName(for keyCode: UInt16, characters: String?) -> String? {
        if let characters {
            let cleaned = characters.lowercased()
            if cleaned.count == 1, !cleaned.contains(" ") {
                return cleaned
            }
        }
        switch keyCode {
        case 0x30: return "tab"
        case 0x31: return "space"
        case 0x24: return "return"
        case 0x35: return "escape"
        case 0x33: return "delete"
        case 0x75: return "deleteForward"
        case 0x73: return "home"
        case 0x77: return "end"
        case 0x74: return "pageup"
        case 0x79: return "pagedown"
        case 0x7E: return "up"
        case 0x7D: return "down"
        case 0x7B: return "left"
        case 0x7C: return "right"
        case 0x7A: return "f1"
        case 0x78: return "f2"
        case 0x63: return "f3"
        case 0x76: return "f4"
        case 0x60: return "f5"
        case 0x61: return "f6"
        case 0x62: return "f7"
        case 0x64: return "f8"
        case 0x65: return "f9"
        case 0x6D: return "f10"
        case 0x67: return "f11"
        case 0x6F: return "f12"
        default: return nil
        }
    }

    public static func flags(for modifierNames: [String]) -> CGEventFlags {
        var flags = CGEventFlags()
        for name in modifierNames {
            switch name.lowercased() {
            case "command", "cmd": flags.insert(.maskCommand)
            case "control", "ctrl": flags.insert(.maskControl)
            case "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: break
            }
        }
        return flags
    }
}
