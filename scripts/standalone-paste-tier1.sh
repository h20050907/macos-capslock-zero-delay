#!/usr/bin/env bash
set -euo pipefail

BIN_DIR="${HOME}/.local/bin"
BIN_PATH="${BIN_DIR}/capslock-guard"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LOG_DIR="${HOME}/Library/Logs"
LOG_PATH="${LOG_DIR}/capslock-guard.log"
UID_NUM="$(id -u)"

OLD_LABEL="com.user.capslockdelay"
OLD_PLIST="${LAUNCH_AGENTS_DIR}/${OLD_LABEL}.plist"
NEW_LABEL="com.user.capslockguard"
NEW_PLIST="${LAUNCH_AGENTS_DIR}/${NEW_LABEL}.plist"

TMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

mkdir -p "${BIN_DIR}" "${LAUNCH_AGENTS_DIR}" "${LOG_DIR}"

echo "[1/5] 停用並移除舊版 10 秒輪詢 LaunchAgent (${OLD_LABEL})..."
launchctl bootout "gui/${UID_NUM}/${OLD_LABEL}" 2>/dev/null || true
rm -f "${OLD_PLIST}"

echo "[2/5] 設定 NSGlobalDomain 隱藏鍵值並重啟 com.apple.hiservices-xpcservice..."
defaults write NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch -int 0
defaults write NSGlobalDomain TISRomanSwitchState -int 1
OLD_HIS_PID="$(pgrep -x com.apple.hiservices-xpcservice 2>/dev/null || true)"
if [[ -n "${OLD_HIS_PID}" ]]; then
    if pkill -9 -x com.apple.hiservices-xpcservice 2>/dev/null; then
        echo "  已強制重啟 com.apple.hiservices-xpcservice (舊 PID: ${OLD_HIS_PID})。"
    else
        echo "  ⚠️ 無法結束 com.apple.hiservices-xpcservice (PID: ${OLD_HIS_PID})，請重新登入或重開機使設定生效。"
    fi
fi

echo "[3/5] 立即套用鍵盤零延遲屬性 (僅針對鍵盤 PrimaryUsagePage=1, PrimaryUsage=6)..."
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --set '{"CapsLockDelay":0,"CapsLockDelayOverride":0,"UserKeyMapping":[]}' >/dev/null

echo "[4/5] 安裝 LaunchAgent (${NEW_LABEL})..."
launchctl bootout "gui/${UID_NUM}/${NEW_LABEL}" 2>/dev/null || true

if xcode-select -p >/dev/null 2>&1 && command -v swiftc >/dev/null 2>&1; then
    echo "  偵測到 Xcode CLT：編譯事件驅動守護程式 (0% CPU 零輪詢)..."
    TMP_SWIFT="${TMP_DIR}/capslock-guard.swift"
    cat > "${TMP_SWIFT}" <<'SWIFT_EOF'
import Cocoa
import Foundation
import IOKit

enum GuardMode: String {
    case native
    case f18

    var payloadJSON: String {
        switch self {
        case .native:
            return #"{"CapsLockDelay":0,"CapsLockDelayOverride":0}"#
        case .f18:
            // 0x700000039 = 30064771129 (Caps Lock), 0x70000006D = 30064771181 (F18)
            return #"{"CapsLockDelay":0,"CapsLockDelayOverride":0,"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":30064771129,"HIDKeyboardModifierMappingDst":30064771181}]}"#
        }
    }
}

private let keyboardMatchingJSON = #"{"PrimaryUsagePage":1,"PrimaryUsage":6}"#

private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func logLine(_ message: String) {
    let ts = isoFormatter.string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

@discardableResult
func applyHidutilProperties(mode: GuardMode, reason: String) -> Int32 {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
    task.arguments = [
        "property",
        "--matching", keyboardMatchingJSON,
        "--set", mode.payloadJSON,
    ]

    let errPipe = Pipe()
    task.standardOutput = FileHandle.nullDevice
    task.standardError = errPipe

    do {
        try task.run()
        task.waitUntilExit()
    } catch {
        logLine("ERROR (\(reason)): failed to launch hidutil: \(error.localizedDescription)")
        return -1
    }

    let status = task.terminationStatus
    if status != 0 {
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        logLine("ERROR (\(reason)): hidutil exited with \(status): \(errText)")
    } else {
        logLine("Applied mode=\(mode.rawValue) (\(reason))")
    }
    return status
}

final class CapsLockGuard {
    private let mode: GuardMode
    private let workQueue = DispatchQueue(label: "com.user.capslockguard.work", qos: .userInitiated)
    private var notifyPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = 0
    private var pendingItems: [DispatchWorkItem] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var observers: [NSObjectProtocol] = []

    init(mode: GuardMode) {
        self.mode = mode
    }

    deinit {
        stop()
    }

    func start() {
        setupSignalHandlers()
        setupIOKitKeyboardObserver()
        setupWorkspaceAndDistributedObservers()

        logLine("capslock-guard started (mode=\(mode.rawValue))")
        // Initial apply immediately + follow-up at +1.0s
        applyHidutilProperties(mode: mode, reason: "startup")
        scheduleApply(delays: [1.0], reason: "startup-followup")
    }

    func stop() {
        for item in pendingItems {
            item.cancel()
        }
        pendingItems.removeAll()

        let wsCenter = NSWorkspace.shared.notificationCenter
        let distCenter = DistributedNotificationCenter.default()
        for obs in observers {
            wsCenter.removeObserver(obs)
            distCenter.removeObserver(obs)
        }
        observers.removeAll()

        if matchedIterator != 0 {
            IOObjectRelease(matchedIterator)
            matchedIterator = 0
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
    }

    private func scheduleApply(delays: [TimeInterval], reason: String) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            for item in self.pendingItems {
                item.cancel()
            }
            self.pendingItems.removeAll()

            for delay in delays {
                let item = DispatchWorkItem { [weak self] in
                    guard let self = self else { return }
                    _ = applyHidutilProperties(mode: self.mode, reason: "\(reason) +\(delay)s")
                }
                self.pendingItems.append(item)
                self.workQueue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    private func setupSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in
                logLine("Received signal \(sig), shutting down.")
                self?.stop()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func setupIOKitKeyboardObserver() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            logLine("ERROR: IONotificationPortCreate failed")
            return
        }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)

        guard let matchingDict = IOServiceMatching("IOHIDEventService") else {
            logLine("ERROR: IOServiceMatching(IOHIDEventService) failed")
            return
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            guard let refcon = refcon else { return }
            let guardObj = Unmanaged<CapsLockGuard>.fromOpaque(refcon).takeUnretainedValue()
            guardObj.handleMatchedServices(iterator: iterator, initialArm: false)
        }

        let kr = IOServiceAddMatchingNotification(
            port,
            kIOMatchedNotification,
            matchingDict,
            callback,
            context,
            &matchedIterator
        )
        if kr != KERN_SUCCESS {
            logLine("ERROR: IOServiceAddMatchingNotification failed with \(kr)")
            return
        }

        // Must drain the initial iterator completely to arm notifications.
        handleMatchedServices(iterator: matchedIterator, initialArm: true)
    }

    private func handleMatchedServices(iterator: io_iterator_t, initialArm: Bool) {
        var matchedKeyboardProducts: [String] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if isKeyboardService(service) {
                let product = stringProperty(service, key: "Product") ?? "Unknown Keyboard"
                matchedKeyboardProducts.append(product)
            }
        }

        if !initialArm && !matchedKeyboardProducts.isEmpty {
            let names = matchedKeyboardProducts.joined(separator: ", ")
            logLine("Keyboard HID service matched: \(names)")
            scheduleApply(delays: [0.15, 1.0], reason: "keyboard-matched")
        }
    }

    private func isKeyboardService(_ service: io_service_t) -> Bool {
        guard
            let usagePage = intProperty(service, key: "PrimaryUsagePage"),
            let usage = intProperty(service, key: "PrimaryUsage")
        else {
            return false
        }
        return usagePage == 1 && usage == 6
    }

    private func intProperty(_ service: io_service_t, key: String) -> Int? {
        guard let cfVal = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (cfVal as? NSNumber)?.intValue
    }

    private func stringProperty(_ service: io_service_t, key: String) -> String? {
        guard let cfVal = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return cfVal as? String
    }

    private func setupWorkspaceAndDistributedObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wakeNames: [(NSNotification.Name, String)] = [
            (NSWorkspace.didWakeNotification, "system-wake"),
            (NSWorkspace.screensDidWakeNotification, "screen-wake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session-active"),
        ]
        for (name, reason) in wakeNames {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleApply(delays: [0.3, 1.5], reason: reason)
            }
            observers.append(obs)
        }

        let distCenter = DistributedNotificationCenter.default()
        let romanObs = distCenter.addObserver(
            forName: Notification.Name("AppleRomanSwitchSettingChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleApply(delays: [0.2], reason: "roman-switch-changed")
        }
        observers.append(romanObs)
    }
}

private func printUsage() {
    let msg = """
    Usage: capslock-guard [--mode native|f18] [--once]
      --mode native   Enforce CapsLockDelay=0 & CapsLockDelayOverride=0 (default)
      --mode f18      Enforce CapsLockDelay=0, CapsLockDelayOverride=0, and remap Caps Lock -> F18
      --once          Apply once synchronously and exit
    """
    print(msg)
}

var mode: GuardMode = .native
var runOnce = false

var i = 1
while i < CommandLine.arguments.count {
    let arg = CommandLine.arguments[i]
    switch arg {
    case "--mode":
        i += 1
        guard i < CommandLine.arguments.count, let parsed = GuardMode(rawValue: CommandLine.arguments[i]) else {
            fputs("Invalid or missing value for --mode (expected native or f18)\n", stderr)
            exit(2)
        }
        mode = parsed
    case "--once":
        runOnce = true
    case "-h", "--help":
        printUsage()
        exit(0)
    default:
        fputs("Unknown argument: \(arg)\n", stderr)
        printUsage()
        exit(2)
    }
    i += 1
}

if runOnce {
    let rc = applyHidutilProperties(mode: mode, reason: "once")
    exit(rc)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let guardDaemon = CapsLockGuard(mode: mode)
guardDaemon.start()
app.run()
SWIFT_EOF

    swiftc -O -swift-version 5 -framework Cocoa -framework IOKit "${TMP_SWIFT}" -o "${BIN_PATH}"
    chmod 755 "${BIN_PATH}"

    cat > "${NEW_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${NEW_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BIN_PATH}</string>
        <string>--mode</string>
        <string>native</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF
else
    echo "  未安裝 Xcode CLT：建立免編譯、僅針對鍵盤的輕量 LaunchAgent (StartInterval=60)..."
    cat > "${NEW_PLIST}" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.user.capslockguard</string>
    <key>ProgramArguments</key>
    <array>
        <string>/usr/bin/hidutil</string>
        <string>property</string>
        <string>--matching</string>
        <string>{"PrimaryUsagePage":1,"PrimaryUsage":6}</string>
        <string>--set</string>
        <string>{"CapsLockDelay":0,"CapsLockDelayOverride":0}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StartInterval</key>
    <integer>60</integer>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
EOF
fi

launchctl bootstrap "gui/${UID_NUM}" "${NEW_PLIST}"

echo "[5/5] 驗證設定結果..."
printf "AppleCapsLockDelayOverrideDurationForLanguageSwitch: "
defaults read NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch
printf "TISRomanSwitchState: "
defaults read NSGlobalDomain TISRomanSwitchState
hidutil property --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --get CapsLockDelayOverride
launchctl print "gui/${UID_NUM}/${NEW_LABEL}" | grep -E '^\s*(state|runs|last exit code) =' || true

echo
echo "✅ 已完成本機 Tier 1 Caps Lock 零延遲永久設定！"
