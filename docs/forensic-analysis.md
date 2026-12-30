# macOS Caps Lock 延遲機制深度逆向與取證報告

**鑑識環境**：`macOS 27.2.1 (26B131) arm64`
**涉事硬體裝置**：
- 內建鍵盤：`Apple Internal Keyboard / Trackpad`（RegistryID `0x100000ab7`、`AppleHIDKeyboardEventDriverV2`、Transport `SPI`、VID `0x05ac`、PID `0x0342`）
- 外接藍牙機械鍵盤：`Kzzi-K75 5.0 `（RegistryID `0x100143d3d`、`AppleUserHIDEventService` / `AppleUserHIDEventDriver`、Transport `Bluetooth Low Energy`、VID `0x3554`、PID `0xfa07`）

---

## 1. 事件管線總覽：按下 Caps Lock 到切換輸入法發生了什麼事？

```text
[鍵盤硬體] Kzzi-K75 5.0 (BLE) / Internal (SPI)
   │  HID UsagePage=0x07, Usage=0x39 (Caps Lock)
   ▼
[WindowServer -> IOHIDKeyboardFilter.plugin]
   ├─ 1. processKeyMappings()          @ 0x587c  (先套用 UserKeyMapping，例如 Caps Lock -> F18)
   ├─ 2. processModifiedKeyState()     @ 0x588c
   ├─ 3. processCapsLockDelay()        @ 0x58d4  <-- 元兇 #1：若 _capsLockDelayMS != 0 且 _capsLockDelayOverrideMS != 0，吞掉 keyDown 並起 75ms 計時器
   └─ 4. processCapsLockState()        @ 0x5930  --> setCapsLockState(1) -> updateCapslockLED() <-- 元兇 #2：同步寫 BLE GATT LED 0x2
   │
   ▼  (IOHIDEventSystemConnection, Monitor/WindowServer)
[com.apple.hiservices-xpcservice / HIToolbox (TISRomanSwitchState=1)]
   ├─ 短按放開 -> 呼叫 TIS 切換 ABC <-> 注音 + CursorUIViewService 浮動氣泡 (元兇 #3)
   ├─ 呼叫 IOHIDServiceClientSetProperty("HIDCapsLockState", false) -> 再觸發一次 updateCapslockLED()
   └─ 呼叫 HIS_XPC_SetCapsLockDelayOverride: -> 把 CapsLockDelayOverride 寫回 -1 (元兇 #1)
```

---

## 2. 元兇 #1 逆向實證：`com.apple.hiservices-xpcservice` 主動把 `CapsLockDelayOverride` 寫回 `-1`

### 2.1 二進位分析

目標檔案：
`/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/Versions/A/XPCServices/com.apple.hiservices-xpcservice.xpc/Contents/MacOS/com.apple.hiservices-xpcservice`

透過 `otool -arch arm64e -tV` 解析 `-[XPCRequestHandler HIS_XPC_SetCapsLockDelayOverride:]` (`0x100003cec`) 與 `-[XPCRequestHandler _setCapsLockDelayOverride:]` (`0x100003e5c`)：

```text
0x100003e84: cbz  w20, 0x100003ec4          ; 若傳入 YES (非 0)，直接設為 @0 (0x10000d888)
...
0x100003ec4: ldrb w8, [x22, #0x620]         ; 檢查快取旗標 (0x100010620)
0x100003ecc: cmp  w8, #0x1
0x100003ed0: b.ne 0x100003ee0
0x100003ed8: ldr  w2, [x8, #0x5d8]          ; 已快取則直接取 0x1000105d8
...
0x100003ee0: mov  w8, #-0x1                 ; 預設值 = -1
0x100003eec: ; CFPreferencesCopyValue(
             ;   "AppleCapsLockDelayOverrideDurationForLanguageSwitch",
             ;   kCFPreferencesAnyApplication,
             ;   kCFPreferencesCurrentUser,
             ;   kCFPreferencesAnyHost)
...
0x100003fc4: cmp  w2, #0xbb9                ; 無號比較 < 3001 (即允許範圍 0..3000 ms)
0x100003fc8: b.lo 0x100003fd0
0x100003fcc: mov  w2, #-0x1                 ; 未設定或超出範圍 -> 強制設為 -1！
0x100003fd4: str  w2, [x8, #0x5d8]          ; 快取於 static 變數，整個 XPC 生命週期不再重讀
0x100003fdc: strb w8, [x22, #0x620]
...
0x100004004: b    _IOHIDServiceClientSetProperty  ; 對 keyboard 寫入 CapsLockDelayOverride = @(w2)
```

**核心結論**：
1. 只要系統中未定義 `AppleCapsLockDelayOverrideDurationForLanguageSwitch`，`hiservices-xpcservice` 在處理 `TISRomanSwitchState = 1` 的語系切換流程時，就會**把 `-1` 快取在記憶體中**，並反覆透過 `IOHIDServiceClientSetProperty` 把裝置的 `CapsLockDelayOverride` 寫回 `-1`。
2. `com.user.capslockdelay.plist` 用 `StartInterval = 10` 每 10 秒跑一次 `hidutil`，不僅產生 50,822 次無謂的行程啟動、每次還對 ~150 個非鍵盤的 SMC/SPU 節點寫屬性，而且只要你切換語系或重連藍牙，`hiservices-xpcservice` 會在 1 秒內把它蓋回 `-1`。

### 2.2 `IOHIDKeyboardFilter.plugin` 的雙重檢查條件

目標檔案：
`/System/Library/HIDPlugins/IOHIDKeyboardFilter.plugin/Contents/MacOS/IOHIDKeyboardFilter`

`IOHIDKeyboardFilter::filter(__IOHIDEvent*)` (`0x58bc..0x58d4`)：

```text
0x58bc: ldr  w8, [x19, #0x190]              ; _capsLockDelayMS (預設 0x4b = 75ms)
0x58c0: cbz  w8, 0x58e4                     ; 若 CapsLockDelay == 0 -> 直接跳過 processCapsLockDelay！
0x58c4: ldr  w8, [x19, #0x194]              ; _capsLockDelayOverrideMS (預設 -1)
0x58c8: cbz  w8, 0x58e4                     ; 若 CapsLockDelayOverride == 0 -> 也跳過！
0x58cc: mov  x0, x19
0x58d0: mov  x1, x20
0x58d4: bl   IOHIDKeyboardFilter::processCapsLockDelay(__IOHIDEvent*)
```

進入 `processCapsLockDelay` (`0x61ac..0x622c`) 後：
- 若 `_capsLockDelayOverrideMS > 0`，計時器使用 `_capsLockDelayOverrideMS`。
- 若 `_capsLockDelayOverrideMS <= 0`（包含 `-1`），改回退使用 `_capsLockDelayMS`（預設 `75ms`），把 Caps Lock 按下事件加上 `Delayed` 標籤並吞掉（回傳 `NULL`），直到計時器到期或被放開取消。

**防禦設計**：
1. 設定 `defaults write NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch -int 0` 並強制重啟 `com.apple.hiservices-xpcservice`（該行程在有 XPC 連線時會忽略 `SIGTERM`，需用 `pkill -9 -x com.apple.hiservices-xpcservice` 才會讓系統在下次呼叫時重建行程並重新載入偏好設定），讓系統本身寫入 `0` 而不是 `-1`。
2. 在 `capslock-guard` 中透過 `hidutil --matching '{"PrimaryUsagePage":1,"PrimaryUsage":6}' --set '{"CapsLockDelay":0,"CapsLockDelayOverride":0}'` 同時將 `+0x190` 與 `+0x194` 設為 `0`。這樣即使未來任何系統元件嘗試將 `CapsLockDelayOverride` 改回 `-1`，`cbz w8, 0x58e4` 仍會因 `CapsLockDelay == 0` 而直接繞過延遲計時器。
   > 注意：`IOHIDKeyboardFilter::setPropertyForClient` 會將 `"CapsLockDelay"` 寫入 `WindowServer` 記憶體中過濾器物件的 `[x19, #0x190]`，但 `copyPropertyForClient` 未實作 `"CapsLockDelay"` 的讀取分支，且驅動層 `ioreg` (`HIDEventServiceProperties`) 也不會回寫此欄位（因此 `ioreg` 仍維持驅動預設值：`AppleHIDKeyboardEventDriverV2` 為 `75`、`AppleUserHIDEventDriver` 為 `(null)`）。實務驗證應以 `AppleCapsLockDelayOverrideDurationForLanguageSwitch == 0`、`com.apple.hiservices-xpcservice` 已切換為新 PID、`hidutil --get` 與 `ioreg` 皆顯示 `CapsLockDelayOverride == 0`，以及 `./scripts/measure-latency.sh` 實測結果為準。

---

## 3. 元兇 #2 實證：BLE 鍵盤的同步 LED 寫入阻塞（30–60ms 常態 + 649ms 凍結）

### 3.1 `updateCapslockLED` 無條件寫入硬體 Element

`IOHIDKeyboardFilter::updateCapslockLED(void const*)` (`0x5130..0x5214`) 會檢查 `HIDCapsLockLED` 是否為 `"Inhibit"`。在一般狀況下（`Kzzi-K75 5.0` 的 `HIDCapsLockLED` 為 `"Off"`），它會直接呼叫：
- `IOHIDServiceSetElementValue(service, 0x8 /* LED */, 0x2 /* CapsLock */, ledState)`
- `IOHIDServiceSetProperty(service, kIOHIDServiceCapsLockLEDOnKey, ...)`

即使 `updateCapslockLED:0->0`（前後 LED 狀態都是 `0`），依然會向下發送實際的 HID Output Report 寫入硬體。

### 3.2 即時系統日誌時間軸（`2026-11-19 22:37:41` – `22:38:38`）

以下為實際從本機 Unified Log 擷取到的事件序列：

1. **原本腳本剛執行就被覆寫回延遲狀態**：
   - `22:37:41.130`：`com.user.capslockdelay` 執行 `hidutil` 結束。
   - `22:37:42.803`：`WindowServer (IOHIDKeyboardFilter)`: `[4296293693] Set capslock state: 1 client: Keyboard`
   - `22:37:42.833`：`IOKit`: `Event latency: 107076333 ns (107.1 ms) type:3 sender:0x100143d3d`
   - `22:37:42.848`：`Set capslock state: 0 client: ... process:com.apple.hiservices-xpcservice`
   - `22:37:44`：`hidutil property --get CapsLockDelayOverride` 顯示 `100143d3d` 已經被系統改回 **`-1`**！

2. **單次按壓觸發 3 次 BLE GATT LED 寫入**：
   - `22:38:21.155`：`Set capslock state: 1 client: Keyboard`
   - `22:38:21.199`：`kernel (AppleUserHIDDrivers.dext)`: `[0x100143d3d] Set LED 0x2: 0 0x0`（第 1 次寫入，約 +44ms）
   - `22:38:21.200`：`Event latency: 121529416 ns (121.5 ms)`
   - `22:38:21.217`：`Set capslock state: 0`（`hiservices-xpcservice` 重設大寫狀態）
   - `22:38:21.245`：`Set LED 0x2: 0 0x0`（第 2 次寫入，+28ms）
   - `22:38:21.276`：`Set LED 0x2: 0 0x0`（第 3 次寫入，+31ms）

3. **BLE GATT 重傳導致 649.4 ms 鍵盤凍結事件**：
   - `22:38:37.925`：`Set capslock state: 1`
   - `22:38:37.970`：`Event latency: 121328291 ns (121.3 ms)`
   - `22:38:37.985`：`Set capslock state: 0`
   - `22:38:38.030`：`Set LED 0x2: 0 0x0`
   - **`22:38:38.680`**：下一個 `Set LED 0x2: 0 0x0` 卡了 **649.4 ms** 才完成！
   - 同時間 `22:38:38.680–22:38:38.683` 湧出一串後續按鍵排隊事件：
     - `Event latency: 607157708 ns (607.2 ms)`
     - `Event latency: 547620791 ns (547.6 ms)`
     - `Event latency: 502667041 ns (502.7 ms)`
     - `Event latency: 486377500 ns (486.4 ms)`

這直接解釋了為什麼即使系統延遲為 0，藍牙機械鍵盤在快速連打時依然偶爾會出現「整個鍵盤頓住半秒、隨後好幾個字一起噴出來」的現象。

---

## 4. 架構取捨：Tier 1 vs Tier 2A vs Tier 2B

- **Tier 1（純原生零延遲，零權限）**：
  - 保留 `TISRomanSwitchState = 1`。
  - 透過 `AppleCapsLockDelayOverrideDurationForLanguageSwitch = 0` + `CapsLockDelay = 0` + `CapsLockDelayOverride = 0`，徹底消除 75ms 系統吞鍵延遲與 `-1` 覆寫競爭。
  - 事件驅動守護程式 `capslock-guard` 僅於啟動、裝置重新掛載（`IOServiceAddMatchingNotification`）、系統/螢幕喚醒與語系通知時觸發，平時 0% CPU。
  - **限制**：`HIToolbox` 的短按切換／長按（~0.4–0.5s）真大寫鎖定判定，以及 `IOHIDKeyboardFilter::updateCapslockLED` 對藍牙鍵盤的 LED 寫入仍然存在。
- **Tier 2A（`F18` 硬體重映射 + Symbolic Hotkey 60，零權限）**：
  - 在 `IOHIDKeyboardFilter::processKeyMappings` 階段（比 `processCapsLockDelay` 和 `processCapsLockState` 更早）將 Caps Lock (`0x700000039`) 映射為 `F18` (`0x70000006D`)，並關閉 `TISRomanSwitchState = 0`。
  - **效果**：`processCapsLockDelay`、`processCapsLockState`、`updateCapslockLED` 與 `hiservices-xpcservice` 完全不會被觸發，藍牙鍵盤切換輸入法零 BLE GATT LED 阻塞（< 5ms）。
- **Tier 2B（`F18` + 原生 `CGEventTap` + `TISSelectInputSource`）**：
  - 需授權「輔助使用 (Accessibility)」，可在 < 5ms 切換的同時補回「長按 >= 350ms 切換真 Caps Lock」與「`Shift + CapsLock` 切換真 Caps Lock」，或以 `--on-keydown` 在按下瞬間完成切換。
