# UVC_Viewer

[English](README.md) · 繁體中文

Caddx Ascent VRX Pro 的 macOS 原生 USB UVC 即時預覽程式。純 Swift / AppKit / AVFoundation，不依賴 FFmpeg、OBS 或第三方套件。

## 系統需求

- macOS 14 Sonoma 或更新版本（Apple Silicon / Intel，依本機架構編譯）。
- Xcode Command Line Tools；不需要完整 Xcode。
- Caddx Ascent VRX Pro，USB 資料線；請先關閉 QuickTime、OBS 等可能正在使用裝置的程式。

## 編譯及啟動

將 ZIP 解壓縮，進入 UVC_Viewer 資料夾：

```sh
xcode-select --install  # 若尚未安裝才需要執行
./build.sh --run
```

若沒有執行權限，可改用 `bash build.sh --run`。產生 `UVC_Viewer.app`，日後可直接從 Finder 啟動。首次使用需要允許相機權限。程式以本機 ad-hoc 簽章建置，不需要 Apple Developer 帳號。

若拒絕授權，請到 System Settings → Privacy & Security → Camera 開啟 UVC_Viewer 的權限，再按 Reconnect 或重新啟動程式。

## 操作

| 操作 | 快捷鍵 |
|---|---|
| 720p@60（預設） | Cmd+1 |
| 1080p@30 | Cmd+2 |
| 重新連線 | Cmd+R |
| 全螢幕（原生 macOS Space，自動隱藏控制列） | F / Ctrl+Cmd+F |
| 顯示/隱藏控制列 | H / Cmd+Shift+H |
| 顯示最後儲存的畫面（再按一次回到即時影像） | L / Cmd+L |
| 瀏覽已儲存畫面（較新 / 較舊） | ← / → |
| 回到即時影像 | Esc |
| 在 Finder 顯示已儲存畫面 | Cmd+Shift+S |
| 離開全螢幕 | F / Ctrl+Cmd+F |
| 開關 fpvOS 的 HUD（fpvOS 來源） | O |
| 在 USB 攝影機與 fpvOS 之間切換 | M / Cmd+T |
| 開關「把按鍵送到 fpvOS 接收機」 | K / Cmd+K |
| 開啟後：接收機的上 / 左 / 下 / 右、確認、返回、錄影 | W A S D、E、Q、R |
| 結束程式 | Cmd+Q |

USB 拔除後會停止擷取；重新插入會藉由裝置通知及每三秒的重試重新建立 session。模式切換也會重建 session，因此會有短暫黑畫面。

## fpvOS：相機的原始串流，加上接收機的 HUD（實驗）

VRX Pro 刷了 [fpvOS](https://github.com/gehee/fpvOS) 之後沒有 USB 攝影機可用。fpvOS 的 `scripts/vrx-hevc.py` 改由 USB 網路送出相機的原始 H.265，fpvOS 來源顯示的就是它，不開 UVC 擷取。加上 `--rtp` 會以這個來源啟動；執行中可用 **M**、Cmd+T 或控制列的 Camera / fpvOS 切換：

```sh
open "$PWD/UVC_Viewer.app" --args --rtp
python3 scripts/vrx-hevc.py --recommended --osd    # 在 fpvOS 的專案目錄執行
```

- `--rtp [埠]` 在 UDP 收 RTP/H.265（預設 5600，也就是 QGroundControl 會用的埠，請先結束它）。只要是依 RFC 7798 送出、使用動態 payload type（96–127）的 H.265 都能收：fpvOS 送的是 96；OpenIPC 相機經 wfb-ng 收下來的串流是 97，同樣能顯示，只是沒有 HUD。每一幀收齊後交給系統的硬體解碼器，解完立刻顯示。掉了封包的那一幀和之後到下一個關鍵幀為止都跳過，不顯示破圖。
- 同一個埠也能收 [QuadRF](https://github.com/ScaleRF/QuadRF) 接收機送來的類比攝影機畫面：不壓縮、一次送一行（QuadRF `sources/demos` 裡的 `quadrf-ntsc-demod --line_udp 主機[:埠]`，或 `ntsc_lines.sh`）。一個 UDP 封包就是畫面的一行，用第一個位元組和 RTP 區分。收到的行每隔幾毫秒就畫上螢幕，所以最新一行以上是這一場的、以下還是上一場的；鏡頭移動時兩者交界處看得到一條接縫。加上 `--line-fields` 則整場收完才顯示：沒有接縫，但最上面一行多等一場（16.7 ms）。傳送端若標明每一行屬於哪一場，兩場會各自畫在自己的列上；同一場相鄰兩行之間的那一列，畫面在動的地方取兩行平均，靜止且另一場那一行有細節的地方就直接用另一場的那一行，攝影機的 OSD 文字因此不會上下跳動。`--line-double` 改回每行畫兩列。`--line-dump 路徑` 把每一場結束時的畫面依序存檔，用來和 `quadrf-ntsc-demod` 自己輸出的畫面比對（兩者位元組完全相同）。流量約 150 Mbit/s，適合有線或頻寬充裕的連線。這個來源沒有 HUD。
- fpvOS 那一側加上 `--osd` 時，接收機會把它畫在 HUD 圖層上的內容一併送出。Viewer 在 TCP 5602 接收（`--osd-port N`，0 表示不收）並疊在影像上，所以 HUD 和接收機自己螢幕上的一模一樣，影像則維持低延遲的原始串流。按 **O** 開關，停止傳來 3 秒後自動隱藏。
- 接收機的選單也畫在這個 HUD 上，可以用鍵盤代替接收機的按鈕來操作。按 **K** 開啟（預設關閉，免得飛行中誤觸打開選單），狀態列會顯示 RECEIVER KEYS ON。**W A S D** 移動，按住會連續；**E** 是確認（在即時畫面時開選單）；**Q** 是返回；**R** 開始或停止錄影。按鍵沿著 HUD 的連線送回去，所以需要 `--osd`。對頻（BIND）仍然只能按實體按鈕。按鍵依鍵位判斷，使用中文輸入法時也一樣有效。
- 模式切換、Reconnect 和「最後畫面」是 UVC 攝影機用的，這個模式下不使用。
- 同一時間只有一個來源在運作。切到攝影機時會關閉兩個埠，這段時間 QGroundControl 可以使用 UDP 5600；切回來會重新開啟，影像在下一個關鍵幀恢復。`--rtp 埠` 和 `--osd-port N` 設定的埠，之後切換時同樣適用。
- `--rtp-dump 路徑` 把顯示過的每一幀存成 Annex B 串流，用來和別的解碼器比對（`ffmpeg -f hevc -i 路徑`）。

HUD 的傳輸格式寫在 `Sources/OSDOverlay.swift` 和 fpvOS 的 `scripts/vrx-rtp/osd.go` 開頭，兩邊的版本必須一致。以 720p60 相機在桌上測過：兩分鐘錄影的每一幀都有顯示，開關 HUD 時流暢度和本程式的 CPU 使用（約一顆核心的 7%）沒有差別。尚未在解鎖飛行時測過。

## 斷訊時自動儲存最後畫面

無人機斷電或訊號中斷時，VRX 會切回 CADDXFPV 開機畫面（No Sig / Transmitter is disconnected）。Viewer 會偵測這個切換，並自動儲存斷訊前最後一張無人機畫面（例如墜機後找飛機用）。

- **判斷方式：** 比較相鄰影格的亮度差（160×90 取樣）。實測 VRX 開機畫面的相鄰影格完全相同（差值 0.00）；即使無人機靜置不動，即時影像因感光元件雜訊與 MJPEG 壓縮，4,750 格中差值最低仍有 0.22。
- **觸發條件：** 連續 60 格即時影像（60 FPS 時約 1 秒）（差值 ≥ 0.10）後，連續 30 格（60 FPS 時約 0.5 秒）影格相同（差值 < 0.05），即判定斷訊。短暫凍結不會觸發。
- **斷電時的實際行為：** 最後一格影像後，VRX 約 2 秒完全不送影格，接著直接顯示靜止的開機畫面（保留無人機最後的 OSD 數值）。
- **選圖：** 剛切換時，開機畫面的第一格與前一格影像差異很大，因此儲存時會與目前的開機畫面比對，略過與開機畫面相似的影格，選擇最新一張真正的無人機畫面。另外會儲存約 1 秒前的一張（`(1s before)`），以防最後一張因訊號變差而出現馬賽克。
- **儲存位置：** `UVC_Viewer.app` 所在資料夾下的 `Last Frames/`；若該資料夾不可寫入（例如 app 放在 `/Applications`），改存到 `~/Pictures/FPV Viewer/`。可用 `--frames-dir PATH` 指定。
- 儲存後畫面上方會顯示「Link lost — last frame saved」，狀態列也會顯示檔名。
- **快速查看：** 按 **L**（或點擊通知、工具列的「Last Frame」縮圖按鈕）即可在 app 內全畫面顯示最後儲存的畫面，全螢幕時也可用；←/→ 瀏覽同一事件的「1 秒前」畫面及更早的事件，再按一次 L、Esc 或工具列的「Last Frame」按鈕回到即時影像，雙擊以「預覽程式」開啟。查看期間即時影像持續在背景接收，返回時不需重新連線。Cmd+Shift+S 在 Finder 中顯示。
- 相關訊息會寫入 Console（`UVC_Viewer: link lost; candidates …`），可用來檢查選圖結果。

## 裝置選擇

預設僅搜尋外接相機，優先找名稱包含 Caddx 或 Ascent 的裝置，否則尋找名稱完全符合 `UVC Camera` 的裝置。不會自動改用 FaceTime 相機。如果多個裝置具有相同名稱，程式會提示必須明確指定 ID。

先結束已執行的 UVC_Viewer，再用以下方式指定名稱或 ID：

```sh
open -a "$PWD/UVC_Viewer.app" --args --device-name "UVC Camera"
open -a "$PWD/UVC_Viewer.app" --args --device-id "YOUR_DEVICE_ID"
```

取得 ID：查看 Console.app 中 `UVC_Viewer:` 的訊息，若找到多個相符裝置會列出 ID。

## 擷取流程

- 依原生解析度及 FPS 範圍選擇 `AVCaptureDevice.Format`，優先使用 `420v` (NV12 video range)。
- 採用裝置公告的精確 `CMTime`，而非將 60.00024 FPS 強行換成 60.0；設定 activeFormat、activeVideoMinFrameDuration 及 activeVideoMaxFrameDuration。
- 在 viewer 使用裝置期間保留 configuration lock，避免 macOS 自動更動擷取格式。停止、切換及結束時釋放 lock。
- `AVCaptureVideoPreviewLayer` 負責顯示；獨立的 `AVCaptureVideoDataOutput` 統計影格、讀取尺寸，並短暫保留最近畫面，用於斷訊時儲存 JPEG。
- `alwaysDiscardsLateVideoFrames = true` 使統計支線不堆積舊影格。
- FPS 為最近兩秒的實際 sample delivery rate；drop 為該 session 中 delegate 報告的丟棄影格累計數，不等於無線鏈路丟包數。
- 超過 0.75 秒沒有新 sample 時，下一次 UI 刷新會遮蔽 preview 並提示 `NO LIVE FRAMES`。若 VRX 本身重複傳送凍結影格或 OSD，sample 仍可能持續進入，故無法偵測所有畫面凍結狀況。

## 建議驗收（先拆除螺旋槳或保持 disarmed）

1. USB 連接 VRX，確認下方 negotiated mode 顯示 1280×720 @ 60.00 FPS，實際尺寸也為 1280×720，FPS 接近 60。
2. Cmd+2 切換 1080p@30，再 Cmd+1 切回，確認每次均能恢復影像。
3. 按 F 進入全螢幕，H 顯示 FPS，再按 F 返回。
4. 拔除 USB，應顯示等待裝置或無新影格；再接上，確認自動恢復。
5. 長時間觀察 FPS 與 drop，並用拍攝實體計時器等方式比較 QuickTime / FFplay / 本 viewer 的端到端延遲。
6. 測試 RF 斷線時 VRX 的表現；確認有獨立可靠的飛行安全措施，不以本 viewer 的警告作為唯一安全判斷。

## 已知限制與驗證狀態

本版本已在 macOS 上編譯並通過本機簽章驗證。原生顯示管線以低延遲為設計目標，但端到端延遲尚未量測。FPS 不能判斷是否為相異的 Air Unit 來源影格，也不能保證螢幕實際顯示率。此程式不是經認證的飛行安全系統。

## Apple API 參考

- https://developer.apple.com/documentation/avfoundation/capture-device-formats
- https://developer.apple.com/documentation/avfoundation/avcapturedevice/activeformat
- https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput/alwaysdiscardslatevideoframes
- https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput/videosettings
- https://developer.apple.com/documentation/avfoundation/avcapturevideopreviewlayer

## 版本與診斷紀錄

### 0.1.1

- 修正 macOS SDK 編譯錯誤：移除 macOS 不支援的 session preset `.inputPriority`，保留原生擷取格式及 configuration lock。

### 0.1.2 — 擷取診斷

先設定 activeFormat 及 frame duration，再加入新的 data output；若支援 420v 就明確設定，否則使用預設未壓縮格式。記錄完整 runtime NSError domain、code、userInfo 與擷取設定。

先結束其他相機程式與既有 viewer，再執行：

```sh
./build.sh
./UVC_Viewer.app/Contents/MacOS/UVC_Viewer 2>&1 | tee capture.log
```

若仍無影格，可結束程式後分別測試：

```sh
./UVC_Viewer.app/Contents/MacOS/UVC_Viewer --probe-only 2>&1 | tee probe.log
./UVC_Viewer.app/Contents/MacOS/UVC_Viewer --default-pixel-format 2>&1 | tee default-format.log
```

Probe 模式刻意不連接 preview layer；若有正常 FPS，表示 data output 能取得影格。黑畫面是預期行為。請勿用 probe 模式飛行。

### 0.1.3 — VRX 開機等待（修正 Capture Error -11800）

**原因：** VRX 開機時，USB 會比影像管線先就緒。若在這段期間開始串流，VRX 只會送出空的 MJPEG 影格（macOS UVC driver 統計約 99% 封包為無效資料，畫面顯示 `NO LIVE FRAMES`）；之後再次開始串流時，VRX 的 USB control endpoint 會停止回應（`-11800`，底層 `0xE00002ED kIOReturnNotResponding` / `0xE00002D6 kIOReturnTimeout`），必須將 VRX 斷電重開才能恢復。舊版每 3 秒自動重試，VRX 一出現在 USB 上約 2 秒就會開始串流，正好落在這段期間。

**修正：**
- VRX 在 USB 上出現（enumerate）未滿 20 秒時，不開始串流，顯示「waiting for it to finish booting」倒數。時間以 IOUSBHostDevice 的 `sessionID`（enumerate 時的 `mach_absolute_time`）計算，因此 viewer 晚於 VRX 啟動時不會多等；無法取得時改以 viewer 第一次看到裝置的時間計算。
- 可用 `--settle-seconds N` 調整等待秒數（實測：2 秒失敗，20 秒成功）。
- 串流中超過 2 秒沒有新影格時，提示將 VRX 斷電重開。此狀態下按 Reconnect 會讓 VRX 停止回應。
- VRX 停止回應時，錯誤訊息改為明確提示斷電重開 VRX，不再只顯示 `-11800`。

```sh
open -a "$PWD/UVC_Viewer.app" --args --settle-seconds 30
```

**排查：** 錯誤原因可在 `UVCAssistant` 的 log 中查看：

```sh
/usr/bin/log show --last 5m --style compact --predicate 'process == "UVCAssistant" AND (eventMessage CONTAINS "Failed" OR eventMessage CONTAINS "TotalFrames")'
```

`SET_CUR Probe control failed … -536870163` 表示 VRX 已停止回應，需斷電重開。

## App 圖示

`make-icon.swift` 以程式繪製 FPV 監視器圖示（mushroom + patch 雙天線、OSD 畫面），`build.sh` 會將 `Assets.car` 與 `AppIcon.icns` 放入 app bundle。圖示資源缺少或圖稿更新時，會使用完整 Xcode 內的 `actool` 重新產生。修改圖示後可執行 `./build.sh --rebuild-icon`。若 Finder / Dock 仍顯示舊圖示，執行 `touch UVC_Viewer.app` 或重新登入。

## 授權

採用 [MIT 授權條款](LICENSE)。
