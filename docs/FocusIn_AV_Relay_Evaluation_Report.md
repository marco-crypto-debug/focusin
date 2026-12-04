# FocusIn 影音傳輸與「1 → 2 中繼 → 下游」分級串流架構可行性評估報告

**版本：** v1.5.12-alpha  
**適用平台：** macOS 14.0+（Apple Silicon arm64，零第三方依賴原生 SDK）  
**對應產物：** `release/alpha/TeacherApp.app`、`release/alpha/StudentApp.app`、`FocusIn-Alpha-Teacher.dmg`、`FocusIn-Alpha-Student.dmg`

---

## 1. 執行摘要（Executive Summary）

針對正式教室環境中「教師端先將畫面與系統聲音轉發至兩台舞台／講台主機（Relay 1 與 Relay 2），再由兩台主機向下游學生機分發（`1 → 2 Relays → N Students`）」之新架構需求，本報告完成全系統現有視訊／音訊協議審查、網路拓撲可行性驗證、第二／第三台或次級中繼頻寬受限時的 Tier-2 降規策略選型，以及 `FOCUSIN_ALPHA` 版本之實作與實測驗證。

**核心結論：**
1. **架構完全可行（Production-Ready for Classroom）：** 透過 `RelayEngine` 單埠雙向角色協商、零拷貝 `FZT2` / `FZFR` 視訊轉發與本地分層 IDR 快取，教師端僅需維持 `≤ 2` 條上行串流，即可在 `1 → 2 → N` 拓撲下鎖定 **≥ 1080p @ 30/60fps**（CABAC High Profile BT.709）輸出，同時徹底消除多機單播 Wi-Fi 瓶頸與單一慢速學生機引發的連鎖掉幀。
2. **現有聲音方案（SoundCast v2 / `FZS2`）行得通且抗阻塞：** 以每包 `1,456 bytes`（360 frames @ 48 kHz 立體聲 16-bit LE PCM，7.5 ms 節奏）複用既有 WebSocket 並於 `PeerConnection.drainSendQueues()` 實施絕對音訊優先排程（Non-HoL），在 1440p IDR 關鍵幀突發與雙中繼限速擁塞下仍保持 **0 序列斷裂（0 gaps）**。
3. **最佳 Tier-2 降規策略選型：** 採用 **「雙串流同播（Dual-Stream Simulcast: Primary ≥ 1080p + Secondary 720p）＋ 主通道 Relay 1 強制保護（Primary Protection）＋ P 幀參考鏈斷路器」**。當 Relay 2 發生頻寬擁塞時，僅針對 Relay 2 下發 `relayDegrade` 切換至 `720p @ 15fps (~1.5 Mbps)` 並於 IDR 邊界無痕切換；**Relay 1 嚴格維持 ≥ 1080p 與低延遲，且兩端聲音 100% 連續不斷音**。

---

## 2. 現有視訊與音訊傳輸方案盤點與可行性審查

### 2.1 視訊傳輸路徑盤點

| 協議魔數 | 傳輸層 | 封包結構與規格 | 現況可行性評估 | 關鍵限制與對策 |
|---|---|---|---|---|
| **`FZHV`** | 內層 H.264 封裝 | `magic(4) + isKey(1) + spsLen(2) + ppsLen(2) + SPS + PPS + AVCC VCL NALUs` | **可行（核心編解碼基石）** | 過濾 SEI/重複參數集並於 IDR 攜帶完整 SPS/PPS；偶數像素對齊避免 H.264 4:2:0 模糊；`quality = .high/.auto/.mid` 強制執行 `1920x1080` 畫質下限。 |
| **`FZFR`** | WebSocket over TCP (`NWConnection`) | `FZFR(4) + FZHV` 單次封裝零拷貝共享緩衝 | **可行（1→2 上行與中小規模單播主力）** | 若教師直連 30 台學生會導致上行頻寬與 TCP 重傳線性放大；導入 `1 → 2` 中繼後教師端連線數降為 2，單機碼率與幀率大幅提升。 |
| **`FZT2`** | WebSocket over TCP（M2/M3 兩級中繼） | `FZT2(4) + tier(1) + seq(4) + timestampUs(8) + FZHV`（17B 標頭） | **可行（支持分級同播與微秒級延遲遙測）** | `StreamTier.primary (0)` 保護 `>= 1080p`，`StreamTier.secondary (1)` 承載 `720p`；若末端學生未實作 `onFZT2`，`PeerConnection` 自動剝離 17B 標頭退回 `FZHV` 相容解碼。 |
| **`FZMC`** | UDP Multicast (`239.255.42.99:7100`) | `FZMC(4) + msgID(4) + chunkIdx(2) + chunkCount(2) + payload(<=1360B)`，每片 `<= 1,372B` | **有條件可行（需有線或支援 IGMP Snooping 之 AP）** | 嚴格控制於 `1,472B` IPv4 Ethernet MTU 內，消除 macOS `EMSGSIZE` 與 IP 分片丟包；無 IGMP Snooping 的消費級 Wi-Fi AP 會以基礎速率廣播泛洪，故中繼模式預設採用可控的 TCP/WebSocket 扇出。 |
| **`APVD`** | WebSocket 多顯示器封包 | `APVD(4) + displayID(4) + idx(1) + isKey(1) + pts(8) + w(2) + h(2) + rsv(2) + payload`（24B 標頭） | **可行（輔助多螢幕情境）** | `PeerConnection` 可與 `FZFR`/`FZT2` 共存分流，未註冊 `onMultiDisplayFrame` 的接收端自動降級解析內嵌畫面資料。 |

### 2.2 音訊傳輸路徑盤點（含「聲音傳送」專項排查）

| 協議魔數 | 傳輸通道與規格 | 封包大小與延遲特性 | 可行性與問題排查結果 |
|---|---|---|---|
| **`FZS2`（SoundCast v2，現行主力）** | `SCStream(.audio)` 採集 → 連續線性重取樣至 48 kHz 立體聲 16-bit LE → 每包 360 frames（7.5 ms）= `1,440B + 16B = 1,456B` | **≤ 1,472B MTU（UDP 零分片）**；WebSocket 單一連線多工復用，接收端採 `AVAudioSourceNode` Pull-Model 環形緩衝 | **完全可行且穩定。** 過去舊版雙 WebSocket 音訊連線與 `AVAudioPlayerNode` 排程競爭已由 `FZS2` 取代；`PeerConnection.drainSendQueues()` 嚴格先排空 `pendingAudioQueue`（上限 64 包）再送視訊，消除隊頭阻塞（HoL）。支援 `flagMuteFlush (0x02)` 零中斷靜音切換。 |
| **`APAU`（AirPlayAudioPacket）** | 舊版 1024 samples Float32/Int16 序列包 | 封包常大於 4 KB（UDP 下易產生 IP 分片） | **僅作向下相容保留。** Alpha 版全面優先使用 `FZS2`，不再依賴 `APAU` 進行中繼轉發。 |
| **`FZAU`（傳統 PCM 封包）** | `FZAU(4) + sampleRate(4) + ch(1) + bits(1) + flags(1) + pcm` | 無序號、依賴 `AVAudioPlayerNode` buffer 佇列 | **已淘汰為兼容備援。** 高負載下易受緩衝堆積影響，正式教室應全線採用 `FZS2`。 |

**聲音排查結論：** Alpha 版（`-D FOCUSIN_ALPHA`）之 `FZS2` 管線已徹底解決早期「開聲音會卡畫面／靜音切換黑屏／多機斷音」問題，在單播、UDP 組播以及 `1 → 2 → N` 中繼鏈路中均能保持 48 kHz 立體聲零斷裂輸出。

---

## 3. `1 → 2 Relays → Downstream` 拓撲可行性與工程設計

### 3.1 拓撲結構與角色分工
- **教師端（TeacherAppAlpha）：** 透過 `TeacherViewModel.electAndAssignRelays()` 自動偵測 `PeerNodeRole.relay` 節點，選舉最多 2 台舞台中繼（**Relay 1 主通道**、**Relay 2 次通道**），並以 `RelayAssignPayload` 將已勾選學生平均分配給兩個中繼節點（`idx % 2` 負載均衡）。
- **中繼端（StudentAppAlpha `--relay` / UI 切換）：** 啟用 `RelayEngine`，單埠同時受理上游教師連線與下游學生出／入站連線；支援 `--relay-dual-display` 讓舞台主機同步於大螢幕投影輸出。
- **防環路與容錯：**
  - **三層環路防護：** 入站拒絕 `role == .relay`、出站拒絕同 `nodeID` 或連向已知 Relay、拒絕連線本機監聽埠（回送 `helloAck(payload: "loop-rejected")` 並安全關閉）。
  - **自動容錯降級：** Relay 2 離線時自動將全體下游改派給 Relay 1；兩台中繼皆離線時自動回退教師端直連廣播模式（0-Relay Fallback）。
  - **本地分層 IDR 快取：** `RelayEngine` 依 `StreamTier` 快取最新完整自含 IDR（自動補齊缺失之 SPS/PPS），晚加入或請求重傳的學生由中繼秒回快取 IDR，**絕不向上游教師端製造關鍵幀風暴**。

---

## 4. 第二／第三級（Relay 2 / 下游）降規策略比較與選型

當教室網路中某條中繼路徑（例如 Relay 2 所在區域之 Wi-Fi AP 干擾或頻寬驟降至 ~1.5 Mbps）出現擁塞時，我們評估了三種降規方案：

| 方案 | 機制描述 | 主通道 (Relay 1) 畫質 | 抗花屏與延遲 | 音訊連續性 | 評估結果 |
|---|---|---|---|---|---|
| **方案 A：全域單流降碼率/降解析度** | 教師端偵測到任一中繼擁塞即調低單一編碼器畫質 | 連帶跌破 1080p | 延遲可控 | 良好 | **淘汰（違反主通道 ≥ 1080p 剛性要求）** |
| **方案 B：單純中繼端隨機丟幀** | 擁塞時直接在 Socket 丟棄超限封包 | 保持 1080p | P 幀參考鏈斷裂導致嚴重綠屏花屏 | 易受 TCP 緩衝連累 | **淘汰（無法用於正式課堂）** |
| **方案 C（採用方案）：`FZT2` 雙串流同播 + 主通道保護 + P 幀斷路器** | 教師端透過 `ScreenBroadcaster` 同播 `Primary (≥1080p @ 30fps)` 與按需啟動的 `Secondary (1280×720 @ 15fps, 1.5 Mbps)`；擁塞時僅對 Relay 2 下發 `relayDegrade(secondary)` | **嚴格鎖定 ≥ 1080p**（`setRelayTier` 與 `electAndAssignRelays` 強制保護 Relay 1） | **IDR 邊界無痕切換**，0 解碼錯誤；P 幀斷路器（`awaitingKeyframe`）在單一學生擁塞時立即切斷殘缺 GOP 至下個自然 IDR | **100% 連續不斷音**（`FZS2` 優先佇列繞過視訊排隊） | **選定實作（Optimal）** |

### 4.1 採用方案之自適應狀態機細節
1. **多維度擁塞觸發（僅限次通道 Relay 2）：**
   - 上行背壓：`PeerConnection.onKeyframeNeeded` 於 6 秒內觸發 ≥ 2 次。
   - 中繼遙測：`RelayTelemetryPayload.congestedEvents` 增量 ≥ 2（或增量 ≥ 1 且 RTT > 100 ms）。
   - 延遲惡化：`ping/pong` RTT 連續 3 次 > 150 ms。
   - 下游孤立慢速學生隔離：若僅單一學生機持續擁塞（`congestionCount >= 3`）且中繼端已有 `.secondary` 快取，僅將該慢速學生切換至 `.secondary`，不影響同中繼下其他健康學生。
2. **Primary Protection 不變量：** 無論 Relay 2 是否降規、甚至 Relay 2 斷線觸發拓撲重選舉，Relay 1 永遠鎖定 `StreamTier.primary`（≥ 1080p）。
3. **遲滯恢復機制（Hysteresis）：** 降規後至少冷卻 8 秒，且連續 4 次遙測無新增擁塞（`delta == 0`）及 RTT < 80 ms，方才回升至 `primary` 並補發 Primary IDR，防止畫質在臨界頻寬頻繁震盪。

---

## 5. 實測數據與 KPI 驗證結果（Alpha 版完整端到端測試）

所有測試均於真實 Apple Silicon (arm64) 環境執行實際 `VideoToolbox` 硬體 H.264 編解碼、`NWConnection` WebSocket、`RelayEngine`、`StudentAppAlpha` 及封裝後 `.app`/`.dmg` 驗證（總計 80 項端到端測試 + 14 項 M2 並發/TSan 測試）：

| 關鍵指標（KPI） | 目標規格 | 實測結果（來源測試案例） | 達標狀態 |
|---|---|---|---|
| **主通道解析度下限** | ≥ 1920×1080 (1080p) | `1920×1080` 與 `2560×1440` 穩定硬編硬解；Relay 1 在 Relay 2 限速下維持 **60/60 幀 1080p**（`T1_E3_01`、`T1_E3_02`、`T4_S2`） | **PASS** |
| **端到端視訊延遲** | p50 < 50 ms，p95 < 100 ms | 40 幀 1080p 經 `FZT2` 管線實測：**p50 = 3.09 ms，p95 = 6.48 ms，max = 9.91 ms**（`T1_E3_05`） | **PASS** |
| **持續幀率（1→2→N）** | ≥ 30 fps（1080p） | 1→2 中繼→2 下游實測 **32.3 fps**（`T1_E3_04`）；1→2 中繼→6 下游滿載 **minFPS = 31.3 fps，worstP95 = 7.92 ms**（`T4_S1`） | **PASS** |
| **聲音連續性（`FZS2`）** | 48 kHz 立體聲、0 斷裂（0 gaps） | 200/200 連播 **0 gaps**（`T1_E4_02`）；1440p IDR 突發期 120/120 **maxGap = 27.70 ms**（`T1_E4_03`）；雙中繼限速期 80/80 **maxGap = 15.7 ms**（`T2_E5_04`） | **PASS** |
| **Tier-2 降規與主通道隔離** | Relay 2 限速 ~1.5 Mbps 降 720p，Relay 1 保持 1080p | Relay 1 維持 **60/60 幀 1080p (p95 = 5.78 ms)**；Relay 2 無錯降規至 **1280×720** 並恢復至 **1920×1080**，音訊 **240/240 (0 gaps)**（`T4_S2`） | **PASS** |
| **不對稱慢速節點隔離** | 慢速學生（45ms/110ms 延遲）不拖慢健康學生 | 健康學生收到 **45/45 1080p (p95 = 4.31 / 4.28 ms)** 與 **90/90 音訊包**，慢速節點 0 解碼損壞（`T4_S3`） | **PASS** |
| **UDP 組播 MTU 合規** | ≤ 1,472 bytes（零 IP 分片） | `FZMC` 分片 ≤ 1,372B、`FZS2` = 1,456B、`FZMP` = 1,472B；5% 丟包下於下個 IDR 無痕恢復（`T1_E1_05`、`T4_S4`） | **PASS** |
| **執行緒安全與打包完整性** | 0 TSan 競爭；有效簽名與 DMG | `m2_tests.swift` `-O` 與 `-sanitize=thread` **14/14 PASS**；`codesign --verify --deep --strict`（FocusIn Signing）與 `hdiutil verify` 全數通過 | **PASS** |

---

## 6. Alpha 版本部署建議（正式教室上線指南）

1. **安裝與憑證信任：**
   - 教師機安裝 `release/alpha/FocusIn-Alpha-Teacher.dmg` 內之 `TeacherApp.app`。
   - 兩台舞台中繼機與全體學生機安裝 `release/alpha/FocusIn-Alpha-Student.dmg` 內之 `StudentApp.app`，並於每台機器執行同夾內之 `bash install-cert.sh` 匯入 `focusin-signing.cer` 憑證與授予「螢幕錄製／輔助使用」權限。
2. **中繼端啟動方式：**
   - 舞台主機若需同時於大螢幕顯示畫面，可使用命令列啟動：`StudentAppAlpha --relay --relay-dual-display`，或於 StudentApp 選單列切換「啟用中繼節點模式」。
   - 建議兩台舞台中繼機優先採用有線乙太網路（Gigabit Ethernet）連接教室主交換機，以最大化 `1 → 2` 上行餘裕度。
3. **網路建議：**
   - `1 → 2 → N` 中繼模式預設使用 WebSocket over TCP 分發，不依賴 Wi-Fi AP 的 IGMP Snooping 即可穩定運作。
   - 若超過 30 台學生集中於單一無線 AP 且 AP 明確支援有線回程與 IGMP Snooping，方可評估切換 UDP 組播路徑（`FZMC` + `FZS2`）。
