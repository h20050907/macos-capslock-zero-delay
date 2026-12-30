import ApplicationServices
import Carbon
import Cocoa
import Foundation
import IOKit
import IOKit.hidsystem

private let f18KeyCode: Int64 = 79

private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

private func logLine(_ message: String) {
    let ts = isoFormatter.string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

final class F18InputSwitcher {
    private let onKeyDownOnly: Bool
    private let longPressSeconds: TimeInterval
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var ioConnect: io_connect_t = 0

    private var isPressed = false
    private var longPressFired = false
    private var handledOnKeyDown = false
    private var longPressWorkItem: DispatchWorkItem?

    init(onKeyDownOnly: Bool, longPressSeconds: TimeInterval = 0.35) {
        self.onKeyDownOnly = onKeyDownOnly
        self.longPressSeconds = longPressSeconds
    }

    deinit {
        stop()
    }

    func start() -> Bool {
        openHIDParamConnect()

        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        let context = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let switcher = Unmanaged<F18InputSwitcher>.fromOpaque(refcon).takeUnretainedValue()
            return switcher.handleEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: context
        ) else {
            fputs("ERROR: Failed to create CGEventTap. Please grant Accessibility permission.\n", stderr)
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        logLine("capslock-f18-switcher started (onKeyDownOnly=\(onKeyDownOnly), longPress=\(Int(longPressSeconds * 1000))ms)")
        return true
    }

    func stop() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let src = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil

        if ioConnect != 0 {
            IOServiceClose(ioConnect)
            ioConnect = 0
        }
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                logLine("Re-enabling CGEventTap after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == f18KeyCode else {
            return Unmanaged.passUnretained(event)
        }

        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if type == .keyDown {
            if isAutoRepeat {
                return nil
            }

            if event.flags.contains(.maskShift) {
                handledOnKeyDown = true
                isPressed = false
                longPressWorkItem?.cancel()
                toggleHardwareCapsLock(reason: "Shift+F18")
                return nil
            }

            if onKeyDownOnly {
                handledOnKeyDown = true
                isPressed = false
                toggleInputSource()
                return nil
            }

            isPressed = true
            longPressFired = false
            handledOnKeyDown = false
            longPressWorkItem?.cancel()

            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.isPressed else { return }
                self.longPressFired = true
                self.toggleHardwareCapsLock(reason: "long-press")
            }
            longPressWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + longPressSeconds, execute: item)
            return nil
        }

        // .keyUp
        longPressWorkItem?.cancel()
        longPressWorkItem = nil

        let shouldToggleInput = isPressed && !longPressFired && !handledOnKeyDown
        isPressed = false
        longPressFired = false
        handledOnKeyDown = false

        if shouldToggleInput {
            toggleInputSource()
        }
        return nil
    }

    private func openHIDParamConnect() {
        if ioConnect != 0 {
            return
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else {
            logLine("WARNING: IOHIDSystem service not found")
            return
        }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &conn)
        if kr == KERN_SUCCESS {
            ioConnect = conn
        } else {
            logLine("WARNING: IOServiceOpen(IOHIDSystem) failed with \(kr)")
        }
    }

    private func toggleHardwareCapsLock(reason: String) {
        openHIDParamConnect()
        guard ioConnect != 0 else { return }

        var state = false
        let getRes = IOHIDGetModifierLockState(ioConnect, Int32(kIOHIDCapsLockState), &state)
        if getRes != KERN_SUCCESS {
            IOServiceClose(ioConnect)
            ioConnect = 0
            openHIDParamConnect()
            guard ioConnect != 0 else { return }
            _ = IOHIDGetModifierLockState(ioConnect, Int32(kIOHIDCapsLockState), &state)
        }

        let target = !state
        let setRes = IOHIDSetModifierLockState(ioConnect, Int32(kIOHIDCapsLockState), target)
        if setRes == KERN_SUCCESS {
            logLine("Caps Lock -> \(target ? "ON" : "OFF") (\(reason))")
        } else {
            logLine("ERROR: IOHIDSetModifierLockState failed with \(setRes)")
        }
    }

    private func toggleInputSource() {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
        ]
        guard let cfList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue(),
              let rawArray = cfList as? [TISInputSource]
        else {
            logLine("ERROR: TISCreateInputSourceList returned empty")
            return
        }

        let sources = rawArray.filter { src in
            guard let cat = stringTISProperty(src, key: kTISPropertyInputSourceCategory) else {
                return false
            }
            return cat == (kTISCategoryKeyboardInputSource as String)
        }

        guard sources.count >= 2 else {
            logLine("WARNING: Fewer than 2 keyboard input sources enabled (\(sources.count))")
            return
        }

        let asciiSource =
            sources.first(where: { stringTISProperty($0, key: kTISPropertyInputSourceID) == "com.apple.keylayout.ABC" })
            ?? sources.first(where: {
                boolTISProperty($0, key: kTISPropertyInputSourceIsASCIICapable) == true
                    && stringTISProperty($0, key: kTISPropertyInputSourceType) == (kTISTypeKeyboardLayout as String)
            })
            ?? sources.first(where: { boolTISProperty($0, key: kTISPropertyInputSourceIsASCIICapable) == true })

        let asciiID = asciiSource.flatMap { stringTISProperty($0, key: kTISPropertyInputSourceID) }

        let imeSource =
            sources.first(where: { stringTISProperty($0, key: kTISPropertyInputSourceID) == "com.apple.inputmethod.TCIM.Zhuyin" })
            ?? sources.first(where: {
                let id = stringTISProperty($0, key: kTISPropertyInputSourceID)
                let kind = stringTISProperty($0, key: kTISPropertyInputSourceType)
                return id != asciiID && kind == (kTISTypeKeyboardInputMode as String)
            })
            ?? sources.first(where: { stringTISProperty($0, key: kTISPropertyInputSourceID) != asciiID })

        guard let targetAscii = asciiSource, let targetIME = imeSource else {
            logLine("WARNING: Could not identify ASCII/IME pair")
            return
        }

        let currentSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let currentID = stringTISProperty(currentSource, key: kTISPropertyInputSourceID) ?? ""
        let imeID = stringTISProperty(targetIME, key: kTISPropertyInputSourceID) ?? ""

        let nextSource = (currentID == imeID) ? targetAscii : targetIME
        let nextID = stringTISProperty(nextSource, key: kTISPropertyInputSourceID) ?? "unknown"
        let status = TISSelectInputSource(nextSource)
        if status != noErr {
            logLine("ERROR: TISSelectInputSource(\(nextID)) failed with \(status)")
        }
    }

    private func stringTISProperty(_ source: TISInputSource, key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(source, key) else {
            return nil
        }
        return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? String
    }

    private func boolTISProperty(_ source: TISInputSource, key: CFString) -> Bool? {
        guard let ptr = TISGetInputSourceProperty(source, key) else {
            return nil
        }
        return (Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? NSNumber)?.boolValue
    }
}

private func printUsage() {
    let msg = """
    Usage: capslock-f18-switcher [--no-longpress] [--on-keydown] [--prompt]
      --no-longpress / --on-keydown   Switch input source immediately on F18 keyDown (0ms, no long-press Caps Lock)
      --prompt                        Prompt macOS Accessibility permission dialog if not trusted
    Default:
      Short tap F18 (<350ms) -> instant ABC <-> Zhuyin switch
      Long press F18 (>=350ms) or Shift+CapsLock -> toggle real Caps Lock
    """
    print(msg)
}

var onKeyDownOnly = false
var shouldPrompt = false

for arg in CommandLine.arguments.dropFirst() {
    switch arg {
    case "--no-longpress", "--on-keydown":
        onKeyDownOnly = true
    case "--prompt":
        shouldPrompt = true
    case "-h", "--help":
        printUsage()
        exit(0)
    default:
        fputs("Unknown argument: \(arg)\n", stderr)
        printUsage()
        exit(2)
    }
}

let trusted: Bool
if shouldPrompt {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    trusted = AXIsProcessTrustedWithOptions(opts)
} else {
    trusted = AXIsProcessTrusted()
}

if !trusted {
    fputs("""
    需要「輔助使用 (Accessibility)」權限才能透過 CGEventTap 攔截 F18：
    1. 開啟「系統設定」->「隱私權與安全性」->「輔助使用」
    2. 加入並啟用執行此程式的終端機 / 二進位檔（或加上 --prompt 參數觸發系統彈窗）
    """, stderr)
    exit(1)
}

let switcher = F18InputSwitcher(onKeyDownOnly: onKeyDownOnly)
guard switcher.start() else {
    exit(1)
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigInt.setEventHandler { switcher.stop(); exit(0) }
sigTerm.setEventHandler { switcher.stop(); exit(0) }
sigInt.resume()
sigTerm.resume()

CFRunLoopRun()
