# macOS Caps Lock 零延遲一勞永逸研究專案 (`macos-capslock-zero-delay`)

本專案針對這台 Mac（實測環境：`macOS 27.2.1 (26B131) arm64`、內建鍵盤 `Apple Internal Keyboard / Trackpad` 與藍牙機械鍵盤 `Kzzi-K75 5.0 `）進行了完整的系統逆向與日誌取證，徹底釐清為什麼常見的 `hidutil property --set '{"CapsLockDelayOverride":0}'` + `LaunchAgent (StartInterval=10)` 在設定完後依然感覺「要按一段時間才有反應」，並提供分層、事件驅動、零輪詢的永久解決方案。

---

## 為什麼你原本的腳本還是會延遲？（三大元兇實證）

透過反組譯系統二進位檔與比對即時 `log show` 時間軸，我們確認了三個互相疊加的根本原因：

1. **元兇 #1（最致命）：`com.apple.hiservices-xpcservice` 主動把 `CapsLockDelayOverride` 覆寫回 `-1`**
   - 當開啟 `TISRomanSwitchState = 1`（使用大寫鎖定鍵切換 ABC）時，`HIToolbox` 會呼叫 `com.apple.hiservices-xpcservice` 的 `-[XPCRequestHandler _setCapsLockDelayOverride:]`。
   - 該函式會讀取隱藏全域偏好 `AppleCapsLockDelayOverrideDurationForLanguageSwitch`（在 `NSGlobalDomain`）；**若未設定，便會預設為 `-1` 並快取於整個 XPC 行程生命週期內，隨時透過 `IOHIDServiceClientSetProperty` 把鍵盤的 `CapsLockDelayOverride` 寫回 `-1`**（重新開啟 75ms 延遲吞鍵保護）。
   - **實測證據**：你的 `com.user.capslockdelay` 在 `22:37:41.130` 剛跑完 `hidutil`，`22:37:42.803` 按 Caps Lock 延遲就已經變回 `107.1 ms`，`22:37:44` 查詢 `Kzzi-K75 5.0`（`0x100143d3d`）的 `CapsLockDelayOverride` 直接是 **`-1`**。原本每 10 秒輪詢一次不僅跑了 50,822 次 `hidutil` 狂掃 ~150 個 SMC 感測器，還總是輸給系統的覆寫。
   - **雙保險解法**：設定 `defaults write NSGlobalDomain AppleCapsLockDelayOverrideDurationForLanguageSwitch -int 0` 並重啟該 XPC 服務，同時在 `IOHIDKeyboardFilter` 同時寫入 `CapsLockDelay = 0` 與 `CapsLockDelayOverride = 0`（事件驅動、只針對鍵盤 `PrimaryUsagePage=1, PrimaryUsage=6`）。

2. **元兇 #2（藍牙鍵盤專屬卡頓）：`IOHIDKeyboardFilter::updateCapslockLED` 同步寫入 BLE LED 造成 30–60ms 常態延遲與高達 649ms 凍結**
   - 在 `TISRomanSwitchState = 1` 下，每輕按一次 Caps Lock，`IOHIDKeyboardFilter` 都會呼叫 `updateCapslockLED`，對 `Kzzi-K75 5.0` 發出 **3 次**同步 BLE GATT 寫入（`Set LED 0x2: 0 0x0`），即使 LED 狀態本來就是 `Off`（`0 -> 0`）。
   - 每次寫入阻塞約 28–45ms；日誌在 `22:38:38.030 -> 22:38:38.680` 更捕捉到一次 BLE 重傳直接卡死鍵盤佇列 **649.4 ms**（後續按鍵排隊延遲 `486–607 ms`）。
   - 因為 `IOHIDKeyboardFilter::processKeyMappings` 執行順序早於 `processCapsLockDelay` / `processCapsLockState`，將 Caps Lock 硬體鍵碼映射為 `F18`（Tier 2）可**100% 繞過** `processCapsLockDelay`、LED 寫入與 `hiservices-xpcservice`，達到 < 5ms 的零卡頓切換。

3. **元兇 #3（macOS 原生設計邏輯）：短按切換 vs 長按大寫鎖定 + `CursorUIViewService` 氣泡**
   - 開啟 `TISRomanSwitchState = 1` 時，短按切換 ABC ↔ 注音，**長按約 0.4–0.5 秒**才是真正鎖定大寫（ALL CAPS），並伴隨游標旁語言氣泡 `CursorUIViewService` 渲染延遲。

---

## 解決方案總覽

| 方案層級 | 安裝腳本 | 所需權限 | 短按切換延遲 (`Kzzi-K75 BLE`) | 內建鍵盤表現 | 真大寫鎖定 (ALL CAPS) | 適用情境 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Tier 1：純原生零延遲修正**（已為你預設套用） | `scripts/install-tier1-native.sh` | **零權限** | 消除系統 75ms 吞鍵延遲；仍受限於 BLE LED 寫入（~30–60ms，偶發重傳卡頓） | **極快（零系統延遲）** | 原生：長按約 0.4–0.5s | 想 100% 保留 macOS 原生手勢與習慣 |
| **Tier 2A：F18 硬體重映射 + 系統快捷鍵** | `scripts/install-tier2-f18.sh` | **零權限** | **< 5ms 零 BLE LED 阻塞、零凍結** | **< 5ms** | 改由選配工具或 `Shift` / 其他鍵 | **機械鍵盤藍牙模式最推薦**（徹底根除 649ms BLE 卡頓） |
| **Tier 2B：F18 + 原生 `CGEventTap` 切換器** | 編譯並執行 `src/capslock-f18-switcher.swift` | 輔助使用 (Accessibility) | **< 5ms（可選 `--on-keydown` 按下即切）** | **< 5ms** | **長按 >= 350ms 或 `Shift+CapsLock`** | 既要藍牙零卡頓，又要長按大寫鎖定 |
| **替代軟體：Karabiner-Elements** | 自行安裝 | DriverKit + 輸入監控 | < 5ms | < 5ms | 自訂規則 | 若已有複雜改鍵需求 |
| **硬體連線方式調整** | Kzzi-K75 切 2.4GHz 接收器或 Type-C 有線 | 無 | 繞過 BLE GATT 瓶頸 | — | 視 Tier 1/2 | 可與 Tier 1 併用消除藍牙 LED 阻塞 |

---

## 快速開始

### 1. 檢查目前系統診斷狀態
```bash
./scripts/diagnose.sh
```

### 2. 即時測量每一次按 Caps Lock 的真實延遲
```bash
./scripts/measure-latency.sh
```

### 3. 目前狀態（Tier 1 已自動套用）
我們已執行 `scripts/install-tier1-native.sh`，將原本每 10 秒輪詢的 `com.user.capslockdelay.plist` 備份至 `backup/` 並卸載，改由編譯至 `~/.local/bin/capslock-guard` 的**事件驅動 Swift 常駐程式**（`com.user.capslockguard`）接管：
- 平常 **0% CPU**，完全不輪詢。
- 僅在開機、系統喚醒、螢幕喚醒、使用者切換、藍牙/USB 鍵盤重連（`IOServiceAddMatchingNotification`）或切換語系開關時即時寫入 `CapsLockDelay=0` 與 `CapsLockDelayOverride=0`。
- 同時已設定 `AppleCapsLockDelayOverrideDurationForLanguageSwitch = 0`，從根源阻止 `com.apple.hiservices-xpcservice` 把值改回 `-1`。

### 4. 若在 Kzzi-K75 藍牙模式下仍想徹底消除 BLE LED 寫入阻塞（升級至 Tier 2A）
```bash
./scripts/install-tier2-f18.sh
```
執行後如果想切回 Tier 1，隨時執行 `./scripts/install-tier1-native.sh` 即可。

### 5. （選配）在 Tier 2A 上加回長按鎖定大寫（Tier 2B）
```bash
swiftc -O -swift-version 5 -framework Cocoa -framework Carbon -framework IOKit \
  src/capslock-f18-switcher.swift -o ~/.local/bin/capslock-f18-switcher
~/.local/bin/capslock-f18-switcher --prompt
```
（加上 `--on-keydown` 可在按下的瞬間切換輸入法、完全不等放開按鍵，同時保留 `Shift + CapsLock` 切換真大寫。）

### 6. 完整還原 / 解除安裝
```bash
./scripts/uninstall.sh
```

---

## 套用到另一台 Mac

每台 Mac 的備份都以本機名稱分開存放（`backup/<LocalHostName>/`），多台電腦共用同一個 Google Drive 資料夾時不會互相覆蓋設定。

### 方法 A：透過 Git Clone（一行指令、Apple Silicon 免裝 Xcode CLT）

先將此專案 clone 到本機，再執行安裝腳本：

- **套用 Tier 1（純原生零延遲修正、零權限）**：
  ```bash
  bash "./scripts/install-tier1-native.sh"
  ```
- **或套用 Tier 2A（藍牙機械鍵盤推薦，徹底繞過 BLE LED 阻塞）**：
  ```bash
  bash "./scripts/install-tier2-f18.sh"
  ```

> 註：若另一台 Mac 已安裝 Xcode Command Line Tools，安裝腳本會直接用 `swiftc` 從 `src/` 編譯對應本機架構（支援 Apple Silicon 與 Intel）。若未安裝 Xcode CLT，腳本會跳過編譯（不觸發系統安裝彈窗）並改用 `dist/` 預編譯執行檔（目前本機 macOS 27.2 SDK 建置出 `arm64` / macOS 12+ 執行檔；若另一台是沒有 Xcode CLT 的 Intel Mac，請改用下方方法 B）。

### 方法 B：另一台 Mac 沒有掛載 Google Drive（直接貼上終端機安裝）

直接把 [scripts/standalone-paste-tier1.sh](scripts/standalone-paste-tier1.sh) 的完整內容複製貼上到另一台 Mac 的終端機執行即可：
- 有裝 Xcode CLT：自動編譯事件驅動版 `capslock-guard`（0% CPU 零輪詢）。
- 沒裝 Xcode CLT：不彈出安裝視窗，改設 `AppleCapsLockDelayOverrideDurationForLanguageSwitch=0` 並建立僅針對鍵盤的輕量 60 秒 LaunchAgent。

---

## 目錄結構

- [README.md](README.md) — 專案總覽與操作指南
- [docs/forensic-analysis.md](docs/forensic-analysis.md) — 完整二進位反組譯與即時系統日誌取證報告
- [src/capslock-guard.swift](src/capslock-guard.swift) — 事件驅動 IOKit + Workspace HID 屬性守護程式
- [src/capslock-f18-switcher.swift](src/capslock-f18-switcher.swift) — 選配 `F18` `CGEventTap` + `TISSelectInputSource` 切換器
- `dist/` — 預編譯執行檔（`arm64`，macOS 12.0+，供未裝 Xcode CLT 的 Apple Silicon Mac 直接部署）
- [scripts/build-dist.sh](scripts/build-dist.sh) — 重建 `dist/` 預編譯執行檔腳本
- [scripts/diagnose.sh](scripts/diagnose.sh) — 唯讀系統診斷腳本
- [scripts/measure-latency.sh](scripts/measure-latency.sh) — 即時 Caps Lock 延遲監測腳本
- [scripts/install-tier1-native.sh](scripts/install-tier1-native.sh) — Tier 1 原生零延遲安裝腳本
- [scripts/install-tier2-f18.sh](scripts/install-tier2-f18.sh) — Tier 2A F18 重映射安裝腳本
- [scripts/standalone-paste-tier1.sh](scripts/standalone-paste-tier1.sh) — 免 Google Drive、免 CLT 獨立一鍵貼上腳本
- [scripts/uninstall.sh](scripts/uninstall.sh) — 完整還原與移除腳本
- `backup/<LocalHostName>/` — 按主機名稱隔離備份原本的 `com.user.capslockdelay.plist` 與 `com.apple.symbolichotkeys.plist`
