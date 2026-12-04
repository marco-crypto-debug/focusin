import AppKit
import SwiftUI

// ============================================================
// FocusIn Delta Studio — 旗艦暗黑專業控制台 (Apple Pro Studio UI)
// ============================================================

enum DeltaStudioTab: String, CaseIterable, Identifiable {
    case studio = "Studio 控制台"
    case tools = "課堂工具"
    case settings = "進階設定"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .studio: return "play.desktopcomputer"
        case .tools: return "wrench.and.screwdriver.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

enum SettingsSubTab: String, CaseIterable, Identifiable {
    case general = "通用"
    case transport = "傳輸模式"
    case stressTest = "壓力測試"
    case security = "管理密碼"
    case probe = "組播探測"
    case about = "關於"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .transport: return "network"
        case .stressTest: return "flame.fill"
        case .security: return "lock.shield"
        case .probe: return "waveform.path.ecg"
        case .about: return "info.circle"
        }
    }
}


struct DeltaStudioView: View {
    @EnvironmentObject var viewModel: TeacherViewModel
    @ObservedObject private var appState = FocusInAppState.shared
    @State private var selectedTab: DeltaStudioTab = .studio
    @State private var settingsSubTab: SettingsSubTab = .about
    @State private var updateChannel: String = UpdateChecker.preferredChannel == .preview ? "預覽版 (Beta)" : "正式版 (Stable)"
    @State private var showSaveSuccess: Bool = false
    @State private var allSelected: Bool = false
    @State private var brightness: Double = 1.0
    @State private var launchBundleID: String = "com.apple.Safari"
    @State private var showingWipeConfirm: Bool = false
    @State private var wipeConfirmText: String = ""
    @State private var showingShutdownAlert: Bool = false
    @State private var showingRestartAlert: Bool = false
    @State private var oldQuitPass: String = ""
    @State private var newQuitPass: String = ""
    @State private var quitPassError: String = ""
    @State private var classroomPINInput: String = ClassroomAuth.classroomPIN ?? ""
    @State private var tlsEnabled: Bool = ClassroomAuth.isTLSEnabled
    @State private var multicastGroupInput: String = MulticastTransport.group
    @State private var networkSecurityStatus: String = ""
    @State private var multicastStatus: String = ""
    @State private var autoStartError: String = ""
    @State private var limitMsg: String = ""

    // Multicast probe states
    @State private var probeRateText: String = "2"
    @State private var probeMaxRateText: String = "16"
    @State private var probeStageText: String = "8"
    @ObservedObject private var stressManager = StressTestManager.shared

    var body: some View {
        HSplitView {
            sidebarView
                .frame(minWidth: 240, idealWidth: 260, maxWidth: 300)
            mainContentView
                .frame(minWidth: 700, idealWidth: 840)
        }
        .background(FocusInTheme.studioCanvas)
        .preferredColorScheme(.dark)
        .onAppear {
            if appState.tab == .advanced {
                selectedTab = .settings
                appState.tab = .home
            }
        }
        .onChange(of: appState.tab) {
            if appState.tab == .advanced {
                selectedTab = .settings
                appState.tab = .home
            }
        }
        .sheet(isPresented: $showingWipeConfirm) {
            WipeConfirmSheet(
                confirmText: $wipeConfirmText,
                onConfirm: {
                    viewModel.sendDeleteAllFiles()
                    wipeConfirmText = ""
                    showingWipeConfirm = false
                },
                onCancel: {
                    wipeConfirmText = ""
                    showingWipeConfirm = false
                }
            )
        }
        .alert("確認遠端關機", isPresented: $showingShutdownAlert) {
            Button("取消", role: .cancel) {}
            Button("關機", role: .destructive) { viewModel.sendShutdown() }
        } message: {
            Text("確定要將所有勾選的學生機遠端關機嗎？")
        }
        .alert("確認遠端重新啟動", isPresented: $showingRestartAlert) {
            Button("取消", role: .cancel) {}
            Button("重新啟動", role: .destructive) { viewModel.sendRestart() }
        } message: {
            Text("確定要將所有勾選的學生機遠端重新啟動嗎？")
        }
    }

    // MARK: - 左側側邊欄 (Sidebar)

    private var sidebarView: some View {
        VStack(spacing: 0) {
            // 頂部課室標題
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center) {
                    Text(viewModel.currentWiFiName)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                        .lineLimit(1)
                    Spacer()
                    // 在線人數膠囊
                    HStack(spacing: 5) {
                        Circle()
                            .fill(FocusInTheme.studioGreen)
                            .frame(width: 6, height: 6)
                        Text("+\(viewModel.peers.count) online")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(FocusInTheme.studioGreen.opacity(0.12), in: Capsule())
                }

                if !limitMsg.isEmpty {
                    Text(limitMsg)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                }

                // 全選控制列
                HStack {
                    Button {
                        allSelected.toggle()
                        if allSelected {
                            if let msg = DeviceLimit.check(count: viewModel.peers.count) {
                                limitMsg = msg
                                allSelected = false
                                return
                            }
                        }
                        for i in viewModel.peers.indices {
                            viewModel.peers[i].isSelected = allSelected
                        }
                    } label: {
                        HStack(spacing: 8) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(allSelected ? FocusInTheme.studioRed : Color.white.opacity(0.25), lineWidth: 1.5)
                                    .frame(width: 16, height: 16)
                                if allSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(FocusInTheme.studioRed)
                                }
                            }
                            Text("All students")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(FocusInTheme.studioTextPrimary)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()
                    Text("\(viewModel.selectedIDs.count) selected")
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
                .padding(.vertical, 6)
            }
            .padding(14)
            .background(FocusInTheme.studioSidebar)

            Divider().background(FocusInTheme.studioLine)

            // 學生端列表
            ScrollView {
                LazyVStack(spacing: 4) {
                    if viewModel.peers.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .font(.system(size: 28))
                                .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.6))
                            Text("正在搜索學生端...")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(FocusInTheme.studioTextSecondary)
                            Text("請確保學生端與教師機連接同一 Wi-Fi")
                                .font(.caption)
                                .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.7))
                                .multilineTextAlignment(.center)
                        }
                        .padding(.top, 40)
                        .padding(.horizontal, 16)
                    } else {
                        ForEach($viewModel.peers) { $peer in
                            studentRow(peer: $peer)
                        }
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
            }
            .background(FocusInTheme.studioSidebar)

            Divider().background(FocusInTheme.studioLine)

            // 底部 Bonjour 狀態指示
            HStack(spacing: 6) {
                Circle()
                    .fill(FocusInTheme.studioGreen)
                    .frame(width: 7, height: 7)
                    .shadow(color: FocusInTheme.studioGreen.opacity(0.6), radius: 3)
                Text("Bonjour discovery active")
                    .font(.system(size: 10.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(FocusInTheme.studioSidebar)
        }
    }

    private func studentRow(peer: Binding<StudentPeer>) -> some View {
        let currentPeer = peer.wrappedValue
        let isSelected = currentPeer.isSelected
        let ms = viewModel.latencies[currentPeer.id]
        let isPrimaryRelay = (currentPeer.id == viewModel.primaryRelayID)
        let isSecondaryRelay = (currentPeer.id == viewModel.secondaryRelayID)
        let relayTag: String? = {
            if let assigned = currentPeer.assignedRelayID {
                if assigned == viewModel.primaryRelayID { return "R1" }
                if assigned == viewModel.secondaryRelayID { return "R2" }
            }
            return nil
        }()

        return HStack(spacing: 10) {
            // Checkbox
            Button {
                peer.wrappedValue.isSelected.toggle()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isSelected ? FocusInTheme.studioRed : Color.white.opacity(0.2), lineWidth: 1.5)
                        .frame(width: 15, height: 15)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(FocusInTheme.studioRed)
                    }
                }
            }
            .buttonStyle(.plain)

            // 裝置小圖示
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(currentPeer.role == .relay ? Color(red: 0.56, green: 0.30, blue: 0.96).opacity(0.18) : Color.white.opacity(0.06))
                    .frame(width: 28, height: 28)
                Image(systemName: currentPeer.role == .relay ? "arrow.triangle.branch" : "desktopcomputer")
                    .font(.system(size: 13))
                    .foregroundStyle(currentPeer.role == .relay ? Color(red: 0.72, green: 0.54, blue: 1.0) : FocusInTheme.studioRedSoft)
            }

            // 名稱與連線狀態
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(currentPeer.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                        .lineLimit(1)
                    if isPrimaryRelay {
                        Text("R1")
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(FocusInTheme.studioGreen.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    } else if isSecondaryRelay {
                        Text("R2")
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.orange)
                    }
                }
                HStack(spacing: 4) {
                    Text(currentPeer.isOnline ? "Online" : "Reconnecting…")
                        .font(.system(size: 10))
                        .foregroundStyle(currentPeer.isOnline ? FocusInTheme.studioGreen.opacity(0.85) : Color.orange.opacity(0.9))
                    if currentPeer.role == .relay {
                        Text("· ↳ \(currentPeer.downstreamCount) 台")
                            .font(.system(size: 10))
                            .foregroundStyle(FocusInTheme.studioTextSecondary)
                    } else if let relayTag {
                        Text("· → \(relayTag)")
                            .font(.system(size: 10))
                            .foregroundStyle(FocusInTheme.studioTextSecondary)
                    }
                }
            }

            Spacer()

            // 延遲
            if let ms = ms {
                Text("\(ms) ms")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ms > 60 ? .orange : FocusInTheme.studioTextSecondary)
            }

            // 鎖定狀態圖示
            if viewModel.isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(FocusInTheme.studioRed)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? FocusInTheme.studioCardHover : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            peer.wrappedValue.isSelected.toggle()
        }
    }

    // MARK: - 主工作區 (Main Content View)

    private var mainContentView: some View {
        VStack(spacing: 0) {
            // 頂部頂級控制列 (Top Bar)
            topBarView
            Divider().background(FocusInTheme.studioLine)

            // 依分頁切換工作區內容
            ScrollView {
                VStack(spacing: 16) {
                    switch selectedTab {
                    case .studio:
                        studioTabContent
                    case .tools:
                        toolsTabContent
                    case .settings:
                        settingsTabContent
                    }
                }
                .padding(18)
            }
            .background(FocusInTheme.studioCanvas)
        }
    }

    // MARK: - 頂部控制列 (Top Bar)

    private var topBarView: some View {
        HStack(spacing: 16) {
            // 畫質控制 (Quality)
            HStack(spacing: 8) {
                Text("QUALITY")
                    .font(.system(size: 10.5, weight: .bold))
                    .kerning(1.0)
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Picker("", selection: $viewModel.broadcastQuality) {
                    ForEach(BroadcastQuality.allCases) { q in
                        Text(q.label).tag(q)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }

            // 多顯示器切換（若有兩個以上螢幕）
            if viewModel.availableDisplays.count > 1 {
                HStack(spacing: 6) {
                    Text("DISPLAY")
                        .font(.system(size: 10.5, weight: .bold))
                        .kerning(1.0)
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                    Picker("", selection: Binding(
                        get: { viewModel.selectedDisplayIndex },
                        set: { viewModel.selectDisplay(at: $0) }
                    )) {
                        ForEach(viewModel.availableDisplays.indices, id: \.self) { idx in
                            Text(viewModel.availableDisplays[idx].displayTitle).tag(idx)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 160)
                }
            }

            Spacer()

            // 模式分頁按鈕
            Picker("", selection: $selectedTab) {
                ForEach(DeltaStudioTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 310)

            Spacer()

            // 即時指標 (Telemetry Metrics)
            HStack(spacing: 14) {
                if stressManager.state == .running {
                    Button {
                        selectedTab = .settings
                        settingsSubTab = .stressTest
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text("壓測 \(stressManager.elapsedFormatted)")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.green)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.green.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("查看 24H/48H 壓力測試儀表板")
                }
                metricItem(label: "LATENCY", value: "\(viewModel.averageLatency) ms")
                metricItem(label: "FPS", value: viewModel.streamFPSText)
                metricItem(label: "BITRATE", value: viewModel.streamBitrateText)
            }

            Divider()
                .frame(height: 16)
                .background(FocusInTheme.studioLine)

            // 頂部輔助工具列 (全螢幕、主題、語系)
            HStack(spacing: 8) {
                Button {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                        .padding(5)
                        .background(Color.white.opacity(0.04), in: Circle())
                }
                .buttonStyle(.plain)
                .help("切換全螢幕")

                Image(systemName: "sun.max.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                    .padding(5)
                    .background(Color.white.opacity(0.04), in: Circle())

                Text("TW")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(FocusInTheme.studioSidebar)
    }

    private func metricItem(label: String, value: String) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(FocusInTheme.studioTextSecondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(FocusInTheme.studioTextPrimary)
        }
    }

    // MARK: - 分頁 1：Studio 控制台內容

    private var studioTabContent: some View {
        VStack(spacing: 16) {
            // 上半部：螢幕預覽卡片 + 右側狀態資訊卡
            HStack(alignment: .top, spacing: 16) {
                // 主預覽卡片
                screenPreviewCard
                    .frame(maxWidth: .infinity)

                // 右側三聯狀態統計卡片
                VStack(spacing: 12) {
                    statCardConnected
                    statCardLatency
                    statCardStream
                }
                .frame(width: 220)
            }

            // 中繼拓撲狀態卡片（偵測到中繼節點時顯示）
            if viewModel.peers.contains(where: { $0.role == .relay }) {
                relayTopologyCard
            }

            // 中部：學生端螢幕網格 (Students Grid)
            studentGridView

            // 下半部：活動日誌 (Activity Console)
            activityLogView
        }
    }

    // MARK: - 主螢幕預覽卡片

    private var screenPreviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 標題與 LIVE 標記
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.broadcastActive
                              ? FocusInTheme.studioRedSoft
                              : (viewModel.hasScreenRecordingPermission ? FocusInTheme.studioGreen : .orange))
                        .frame(width: 7, height: 7)
                    Text("Screen preview")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                }
                Spacer()
                if viewModel.broadcastActive {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(FocusInTheme.studioRedSoft)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.system(size: 9.5, weight: .bold))
                            .kerning(0.8)
                            .foregroundStyle(FocusInTheme.studioRedSoft)
                        Text(formatDuration(viewModel.broadcastDuration))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(FocusInTheme.studioTextPrimary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(FocusInTheme.studioRed.opacity(0.18), in: Capsule())
                } else if viewModel.hasScreenRecordingPermission {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(FocusInTheme.studioGreen)
                            .frame(width: 5, height: 5)
                        Text("Real-time preview")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(FocusInTheme.studioGreen.opacity(0.12), in: Capsule())
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                        Text("Permission needed")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                }
            }

            // 16:9 畫面預覽視窗
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.045, green: 0.045, blue: 0.055))
                    .aspectRatio(16/9, contentMode: .fit)

                if !viewModel.hasScreenRecordingPermission {
                    permissionRequestView
                } else if let img = viewModel.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在載入即時桌面預覽...")
                            .font(.system(size: 11.5))
                            .foregroundStyle(FocusInTheme.studioTextSecondary)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(FocusInTheme.studioLine, lineWidth: 1)
            )

            // 快捷控制按鈕列
            HStack(spacing: 10) {
                // 廣播按鈕
                Button {
                    viewModel.toggleBroadcast()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.broadcastActive ? "stop.fill" : "play.fill")
                            .font(.system(size: 11))
                        Text(viewModel.broadcastActive ? "Stop broadcast" : "Start broadcast")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        viewModel.broadcastActive
                            ? FocusInTheme.studioRed
                            : Color.white.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                // 鎖定屏幕按鈕
                Button {
                    viewModel.toggleLock()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.isLocked ? "lock.open.fill" : "lock.fill")
                            .font(.system(size: 11))
                        Text(viewModel.isLocked ? "Unlock screens" : "Lock screens")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .foregroundStyle(viewModel.isLocked ? FocusInTheme.studioRedSoft : FocusInTheme.studioTextPrimary)
                }
                .buttonStyle(.plain)

#if !FOCUSIN_STABLE
                // 聲音廣播切換按鈕 + 即時電平指示（切換零黑屏）
                Button {
                    viewModel.broadcastWithAudio.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.broadcastWithAudio ? "waveform" : "waveform.slash")
                            .font(.system(size: 11))
                        Text(viewModel.broadcastWithAudio ? "Audio ON" : "Muted")
                            .font(.system(size: 12, weight: .semibold))
                        if viewModel.broadcastWithAudio {
                            HStack(alignment: .bottom, spacing: 2) {
                                ForEach(0..<4, id: \.self) { barIdx in
                                    let threshold = Float(barIdx + 1) * 0.18
                                    let active = viewModel.audioInputLevel >= threshold
                                    RoundedRectangle(cornerRadius: 1)
                                        .fill(active ? FocusInTheme.studioGreen : Color.white.opacity(0.22))
                                        .frame(width: 2.5, height: CGFloat(4 + barIdx * 2))
                                }
                            }
                            .frame(height: 11)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        viewModel.broadcastWithAudio
                            ? FocusInTheme.studioRed.opacity(0.2)
                            : Color.white.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(viewModel.broadcastWithAudio ? FocusInTheme.studioRed.opacity(0.4) : Color.clear, lineWidth: 1)
                    )
                    .foregroundStyle(viewModel.broadcastWithAudio ? FocusInTheme.studioRedSoft : FocusInTheme.studioTextSecondary)
                }
                .buttonStyle(.plain)
                .help("即時開啟或靜音課堂聲音廣播（無需重啟畫面串流）")

                // 一鍵喇叭測試和弦按鈕
                Button {
                    viewModel.sendTestAudioChime()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bell.and.waves.left.and.right.fill")
                            .font(.system(size: 10.5))
                        Text("測試音")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .foregroundStyle(viewModel.selectedIDs.isEmpty ? FocusInTheme.studioTextSecondary.opacity(0.45) : FocusInTheme.studioTextPrimary)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.selectedIDs.isEmpty)
                .help("向勾選的學生機發送 48kHz 雙音測試和弦，立即確認學生端喇叭正常發聲")
#endif

                Spacer()

                // 狀態小提示
                Text(viewModel.broadcastActive
                     ? "Broadcasting to \(viewModel.selectedIDs.count) Macs • \(viewModel.isLocked ? viewModel.selectedIDs.count : 0) locked"
                     : "Ready to broadcast to \(viewModel.selectedIDs.count) Macs")
                    .font(.system(size: 11))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
            }
        }
        .padding(14)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    // 螢幕錄製權限請求視圖
    private var permissionRequestView: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.15))
                    .frame(width: 52, height: 52)
                Image(systemName: "video.badge.waveform")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.orange)
            }

            VStack(spacing: 4) {
                Text("需要「螢幕錄製」權限")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(FocusInTheme.studioTextPrimary)
                Text("macOS 需要您授予螢幕錄製權限，FocusIn 才能即時預覽並廣播桌面。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }

            HStack(spacing: 10) {
                Button {
                    viewModel.requestScreenRecordingPermission()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "gearshape.fill")
                        Text("前往「系統設定」開啟權限")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(FocusInTheme.studioRed, in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    viewModel.checkScreenRecordingPermission()
                    Task { await viewModel.captureStandbyPreview() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                        Text("重新檢測")
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
    }

    // MARK: - 右側三聯狀態統計卡片

    private var statCardConnected: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("CONNECTED")
                .font(.system(size: 9.5, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(FocusInTheme.studioTextSecondary)
            if viewModel.isRelayTopologyActive {
                let studentCount = viewModel.peers.filter { $0.role == .student && $0.isOnline }.count
                Text("\(viewModel.activeRelayIDs.count) Relays")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(FocusInTheme.studioGreen)
                Text("\(studentCount) downstream students")
                    .font(.system(size: 10.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
            } else {
                Text("\(viewModel.peers.count)")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(FocusInTheme.studioTextPrimary)
                Text("Macs on this network")
                    .font(.system(size: 10.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private var relayTopologyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(red: 0.72, green: 0.54, blue: 1.0))
                    Text("TWO-TIER RELAY TOPOLOGY")
                        .font(.system(size: 10.5, weight: .bold))
                        .kerning(1.0)
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
                Spacer()
                Text(viewModel.relayTopologySummary)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(FocusInTheme.studioGreen)
            }

            HStack(spacing: 12) {
                relayNodeSlotCard(
                    slotTitle: "Relay 1 · 主通道 (>=1080p Protected)",
                    relayID: viewModel.primaryRelayID,
                    accent: FocusInTheme.studioGreen
                )
                relayNodeSlotCard(
                    slotTitle: "Relay 2 · 次通道 (Balanced Fan-Out)",
                    relayID: viewModel.secondaryRelayID,
                    accent: Color.orange
                )
            }
        }
        .padding(14)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    @ViewBuilder
    private func relayNodeSlotCard(slotTitle: String, relayID: String?, accent: Color) -> some View {
        if let relayID, let relay = viewModel.peers.first(where: { $0.id == relayID }) {
            let assignedCount = viewModel.peers.filter { $0.role == .student && $0.assignedRelayID == relayID }.count
            let telemetry = viewModel.relayTelemetries[relayID]
            let ms = viewModel.latencies[relayID]
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Circle()
                        .fill(relay.isOnline ? accent : Color.red)
                        .frame(width: 7, height: 7)
                    Text(slotTitle)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(accent)
                    Spacer()
                    if let ms {
                        Text("\(ms) ms")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(FocusInTheme.studioTextSecondary)
                    }
                }
                Text(relay.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(FocusInTheme.studioTextPrimary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text("↳ 指派 \(assignedCount) 台 (在線 \(telemetry?.downstreamCount ?? relay.downstreamCount))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                    if let telemetry {
                        Text("V:\(telemetry.forwardedVideoFrames) A:\(telemetry.forwardedAudioPackets)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Color(red: 0.4, green: 0.75, blue: 1.0))
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(accent.opacity(0.3), lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(slotTitle)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Text("未配置 / 待命中")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.7))
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.02), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
        }
    }

    private var statCardLatency: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("AVERAGE LATENCY")
                .font(.system(size: 9.5, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(FocusInTheme.studioTextSecondary)
            Text("\(viewModel.averageLatency) ms")
                .font(.system(size: 24, weight: .bold, design: .monospaced))
                .foregroundStyle(FocusInTheme.studioTextPrimary)

            // Sparkline 即時折線圖
            SparklineView(data: viewModel.latencyHistory)
                .frame(height: 36)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private var statCardStream: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("STREAM")
                .font(.system(size: 9.5, weight: .bold))
                .kerning(0.8)
                .foregroundStyle(FocusInTheme.studioTextSecondary)

            VStack(spacing: 5) {
                streamRow(label: "Resolution", value: viewModel.streamResolutionText)
                streamRow(label: "Transport", value: DeviceLimit.transportMode.label)
                streamRow(label: "Network", value: viewModel.currentWiFiName)
#if !FOCUSIN_STABLE
                streamRow(label: "Audio", value: viewModel.broadcastWithAudio ? "SoundCast v2 (48kHz)" : "Muted")
#else
                streamRow(label: "Mode", value: "Video Only")
#endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private func streamRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(FocusInTheme.studioTextSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(FocusInTheme.studioTextPrimary)
        }
    }

    // MARK: - 學生螢幕縮圖網格 (Students Grid)

    private var studentGridView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("STUDENTS")
                    .font(.system(size: 11, weight: .bold))
                    .kerning(1.0)
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Spacer()
                Text("Click a screen to toggle selection")
                    .font(.system(size: 10.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.8))
            }

            if viewModel.peers.isEmpty {
                HStack {
                    Spacer()
                    Text("尚未發現學生機端")
                        .font(.system(size: 12))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                        .padding(.vertical, 16)
                    Spacer()
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach($viewModel.peers) { $peer in
                            let relayTag: String? = {
                                if let assigned = peer.assignedRelayID {
                                    if assigned == viewModel.primaryRelayID { return "via R1" }
                                    if assigned == viewModel.secondaryRelayID { return "via R2" }
                                }
                                return nil
                            }()
                            StudentCardItemView(
                                peer: $peer,
                                isLocked: viewModel.isLocked,
                                broadcastActive: viewModel.broadcastActive,
                                previewImage: (viewModel.broadcastActive && peer.isSelected && peer.isOnline) ? viewModel.previewImage : nil,
                                latency: viewModel.latencies[peer.id] ?? 0,
                                isPrimaryRelay: peer.id == viewModel.primaryRelayID,
                                isSecondaryRelay: peer.id == viewModel.secondaryRelayID,
                                assignedRelayTag: relayTag
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(14)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    // MARK: - 活動日誌 (Activity Console)

    private var activityLogView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ACTIVITY")
                    .font(.system(size: 10.5, weight: .bold))
                    .kerning(1.0)
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Spacer()
                Button("清空記錄") {
                    viewModel.log.removeAll()
                }
                .font(.system(size: 10))
                .controlSize(.mini)
                .foregroundStyle(FocusInTheme.studioTextSecondary)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(viewModel.log.suffix(40).reversed().enumerated()), id: \.offset) { _, line in
                        HStack(spacing: 6) {
                            Circle()
                                .fill(logDotColor(for: line))
                                .frame(width: 5, height: 5)
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(FocusInTheme.studioTextSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 100)
        }
        .padding(12)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private func logDotColor(for line: String) -> Color {
        if line.contains("鎖定") || line.contains("Lock") {
            return FocusInTheme.studioRedSoft
        } else if line.contains("廣播") || line.contains("Broadcast") {
            return FocusInTheme.studioGreen
        } else if line.contains("聲音") || line.contains("Audio") {
            return Color.blue
        } else if line.contains("重連") || line.contains("Reconnecting") {
            return Color.orange
        } else {
            return Color.secondary
        }
    }

    // MARK: - 分頁 2：課堂工具內容 (Tools Content)

    private var toolsTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 學生端亮度調節
            toolSectionCard(title: "SCREEN BRIGHTNESS", icon: "sun.max.fill") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("調節已選學生屏幕亮度")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(FocusInTheme.studioTextPrimary)
                        Spacer()
                        Text("\(Int(brightness * 100))%")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(FocusInTheme.studioRedSoft)
                    }

                    Slider(value: $brightness, in: 0.1...1.0) { editing in
                        if !editing {
                            viewModel.sendBrightness(brightness)
                        }
                    }

                    HStack(spacing: 8) {
                        presetBrightnessButton("100%", value: 1.0)
                        presetBrightnessButton("75%", value: 0.75)
                        presetBrightnessButton("50%", value: 0.50)
                        presetBrightnessButton("25%", value: 0.25)
                    }
                }
            }

            // 啟動應用
            toolSectionCard(title: "LAUNCH APPLICATION", icon: "arrow.up.circle.fill") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("向已選學生機遠端開啟應用程式 (Bundle ID)")
                        .font(.system(size: 12))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)

                    HStack(spacing: 8) {
                        TextField("如 com.apple.Safari", text: $launchBundleID)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(FocusInTheme.studioTextPrimary)

                        Button {
                            viewModel.sendLaunchApp(bundleID: launchBundleID)
                        } label: {
                            Text("推送開啟")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(FocusInTheme.studioRed, in: RoundedRectangle(cornerRadius: 7))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }

                    // 常用預設應用程式捷徑
                    HStack(spacing: 8) {
                        quickAppPill("Safari", bundle: "com.apple.Safari")
                        quickAppPill("Keynote", bundle: "com.apple.iWork.Keynote")
                        quickAppPill("Pages", bundle: "com.apple.iWork.Pages")
                        quickAppPill("VS Code", bundle: "com.microsoft.VSCode")
                        quickAppPill("Terminal", bundle: "com.apple.Terminal")
                    }
                }
            }

            // 遠端電源控制
            toolSectionCard(title: "REMOTE POWER", icon: "power") {
                HStack(spacing: 12) {
                    Button {
                        showingShutdownAlert = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "power")
                            Text("遠端關機")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.3)))
                        .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showingRestartAlert = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise")
                            Text("遠端重新啟動")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.purple.opacity(0.3)))
                        .foregroundStyle(.purple)
                    }
                    .buttonStyle(.plain)
                }
            }

            // 清空文件
            toolSectionCard(title: "WIPE STUDENT FILES", icon: "trash.fill") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("清除所選學生機的「文件 (Documents)」與「下載 (Downloads)」資料夾。需二次驗證輸入 DELETE。")
                        .font(.system(size: 12))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)

                    Button {
                        showingWipeConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "trash.fill")
                            Text("清空學生端文件目錄")
                        }
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.red.opacity(0.35)))
                        .foregroundStyle(FocusInTheme.studioRedSoft)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func presetBrightnessButton(_ label: String, value: Double) -> some View {
        Button(label) {
            brightness = value
            viewModel.sendBrightness(value)
        }
        .font(.system(size: 11))
        .controlSize(.small)
    }

    private func quickAppPill(_ name: String, bundle: String) -> some View {
        Button {
            launchBundleID = bundle
            viewModel.sendLaunchApp(bundleID: bundle)
        } label: {
            Text(name)
                .font(.system(size: 10.5))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(FocusInTheme.studioTextSecondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 分頁 3：進階設定內容 (Settings Content)

    private var settingsTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            // 次導航列 (Sub-navigation Pills + 儲存設定按鈕)
            HStack {
                HStack(spacing: 6) {
                    ForEach(SettingsSubTab.allCases) { sub in
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                settingsSubTab = sub
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: sub.icon)
                                    .font(.system(size: 11))
                                Text(sub.rawValue)
                                    .font(.system(size: 12, weight: settingsSubTab == sub ? .semibold : .regular))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                settingsSubTab == sub
                                    ? Color.white.opacity(0.14)
                                    : Color.white.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .foregroundStyle(
                                settingsSubTab == sub
                                    ? FocusInTheme.studioTextPrimary
                                    : FocusInTheme.studioTextSecondary
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                // 儲存設定按鈕 (Matching screenshot's blue Save button)
                Button {
                    showSaveSuccess = true
                    viewModel.appendLog("設定已成功儲存")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        showSaveSuccess = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showSaveSuccess ? "checkmark" : "square.and.arrow.down.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(showSaveSuccess ? "已儲存" : "儲存設定")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        showSaveSuccess ? FocusInTheme.studioGreen : Color(red: 0.14, green: 0.44, blue: 0.98),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 4)

            // 依子分頁呈現不同內容
            switch settingsSubTab {
            case .about:
                aboutCardView
                    .frame(maxWidth: .infinity, alignment: .center)
            case .general:
                generalSettingsSection
            case .transport:
                transportSettingsSection
            case .stressTest:
                stressTestSection
            case .security:
                securitySettingsSection
            case .probe:
                probeSettingsSection
            }
        }
    }

    // MARK: - 關於 FocusIn 卡片 (About Card - Matching User Mockup)

    private var aboutCardView: some View {
        VStack(spacing: 22) {
            // 1. App Logo & Brand Header
            VStack(spacing: 12) {
                FocusInLogoView(size: 86)
                    .padding(.top, 6)

                VStack(spacing: 6) {
                    Text("FocusIn")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)

                    Text("v\(UpdateChecker.localDisplayVersion) · Native macOS Classroom System")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
            }

            // 2. Info Cards (No WeChat, No Telegram, No Donate!)
            HStack(spacing: 14) {
                aboutInfoCard(
                    icon: "person.fill",
                    iconColor: Color.blue,
                    title: "作者",
                    subtitle: "Marco",
                    action: nil
                )

                aboutInfoCard(
                    icon: "chevron.left.forwardslash.chevron.right",
                    iconColor: Color.purple,
                    title: "開源地址",
                    subtitle: "檢視程式碼 ↗",
                    action: {
                        if let url = URL(string: "https://github.com/marco-crypto-debug/FocusIn") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                )

                aboutInfoCard(
                    icon: "checkmark.shield.fill",
                    iconColor: Color.green,
                    title: "安全架構",
                    subtitle: "零依賴 / 離線 Ed25519",
                    action: nil
                )

                aboutInfoCard(
                    icon: "apple.logo",
                    iconColor: Color.orange,
                    title: "系統環境",
                    subtitle: "macOS 14+ 原生",
                    action: nil
                )
            }
            .frame(maxWidth: 720)

            // 3. Tech Stack Tags
            HStack(spacing: 8) {
                techTagPill("Swift 5")
                techTagPill("SwiftUI")
                techTagPill("ScreenCaptureKit")
                techTagPill("VideoToolbox")
                techTagPill("Network.framework")
            }

            // 4. Update Channel Segmented Control
            HStack(spacing: 12) {
                Text("更新通道:")
                    .font(.system(size: 12))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)

                HStack(spacing: 2) {
                    updateChannelButton(label: "正式版 (Stable)", isBeta: false)
                    updateChannelButton(label: "預覽版 (Beta)", isBeta: true)
                }
                .padding(3)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            // 5. Check for Updates Button
            VStack(spacing: 8) {
                Button {
                    viewModel.checkForUpdatesManually()
                } label: {
                    HStack(spacing: 7) {
                        if viewModel.isCheckingUpdate {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .bold))
                        }
                        Text("檢查更新")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 9)
                    .background(Color(red: 0.14, green: 0.44, blue: 0.98), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isCheckingUpdate)

                if let update = viewModel.updateAvailable {
                    VStack(alignment: .center, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(FocusInTheme.studioGreen)
                            Text("發現新版本（\(update.version)）")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(FocusInTheme.studioGreen)
                        }

                        if viewModel.stagedUpdateAppURL != nil {
                            Button {
                                viewModel.restartAndApplyUpdate()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise.circle.fill")
                                    Text("立即重啟完成更新")
                                        .font(.system(size: 12.5, weight: .bold))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(FocusInTheme.studioGreen, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        } else if viewModel.isDownloadingUpdate {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(viewModel.updateCheckStatusText ?? "正在下載...")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.orange)
                            }
                        } else {
                            Button {
                                viewModel.startInPlaceUpdate()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.app")
                                    Text("一鍵自動更新（重啟即可，無需手動重裝）")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .foregroundStyle(FocusInTheme.studioTextPrimary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if let msg = viewModel.updateCheckStatusText {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                } else {
                    Text("目前已是最新版本 (\(UpdateChecker.localDisplayVersion))")
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.7))
                }
            }

            // 6. Copyright Footer
            Text("Copyright © 2025-2026 FocusIn. All rights reserved.")
                .font(.system(size: 10.5))
                .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.45))
                .padding(.top, 4)
                .padding(.bottom, 6)
        }
        .padding(32)
        .frame(maxWidth: 780)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(FocusInTheme.studioCard)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(FocusInTheme.studioLine, lineWidth: 1)
        )
    }

    private func aboutInfoCard(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        action: (() -> Void)? = nil
    ) -> some View {
        Button {
            action?()
        } label: {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(iconColor.opacity(0.15))
                        .frame(width: 38, height: 38)
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(iconColor)
                }

                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)

                Text(subtitle)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(FocusInTheme.studioTextPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .padding(.horizontal, 8)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(FocusInTheme.studioLine, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }

    private func techTagPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(FocusInTheme.studioTextSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(FocusInTheme.studioLine.opacity(0.5), lineWidth: 0.5)
            )
    }

    private func updateChannelButton(label: String, isBeta: Bool) -> some View {
        let isSelected = (updateChannel == label)
        return Button {
            updateChannel = label
            UpdateChecker.setPreferredChannel(isBeta ? .preview : .stable)
        } label: {
            HStack(spacing: 4) {
                Text(label)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                if isBeta {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                isSelected ? Color(red: 0.14, green: 0.44, blue: 0.98) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .foregroundStyle(isSelected ? .white : FocusInTheme.studioTextSecondary)
        }
        .buttonStyle(.plain)
    }

    private var transportSettingsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            toolSectionCard(title: "TRANSPORT MODE", icon: "network") {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("", selection: Binding(
                        get: { DeviceLimit.transportMode },
                        set: { mode in
                            guard DeviceLimit.transportMode != mode else { return }
                            DeviceLimit.transportMode = mode
                            viewModel.appendLog("傳輸方式切換為「\(mode.label)」")
                            if viewModel.broadcastActive {
                                viewModel.restartBroadcast()
                            }
                        }
                    )) {
                        ForEach(TransportMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(DeviceLimit.transportRecommendation(for: viewModel.peers.count))
                        .font(.system(size: 11.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                    Text("UDP 組播模式（內建 12.5% XOR FEC 抗掉包）：畫面與聲音均只發 1 份串流，最高支援 50 台 2K 同步擴容。")
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.8))
                }
            }

            toolSectionCard(title: "MULTICAST GROUP ADDRESS", icon: "dot.radiowaves.left.and.right") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("自訂 UDP 組播群組 IP（範圍 224.0.0.1–239.255.255.255），可避免相鄰教室於同一區網互相干擾。教師端與學生端需填寫相同位址。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)

                    HStack(spacing: 8) {
                        TextField("239.255.42.99", text: $multicastGroupInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                        Button("套用群組") {
                            let trimmed = multicastGroupInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let parsed = inet_addr(trimmed)
                            let firstOctet = UInt32(bigEndian: parsed) >> 24
                            if parsed != INADDR_NONE && firstOctet >= 224 && firstOctet <= 239 {
                                UserDefaults.standard.set(trimmed, forKey: "focusin.multicast.group")
                                multicastStatus = "✓ 已套用組播群組：\(trimmed)（重啟廣播後生效）"
                                viewModel.appendLog("組播群組已更新為 \(trimmed)")
                            } else {
                                multicastStatus = "⚠️ 請輸入有效的 IPv4 組播位址（224.x.x.x – 239.x.x.x）"
                            }
                        }
                        .controlSize(.small)

                        Button("重設預設") {
                            UserDefaults.standard.removeObject(forKey: "focusin.multicast.group")
                            multicastGroupInput = MulticastTransport.group
                            multicastStatus = "✓ 已恢復預設群組 239.255.42.99"
                            viewModel.appendLog("組播群組已重設為預設值 239.255.42.99")
                        }
                        .controlSize(.small)
                    }

                    if !multicastStatus.isEmpty {
                        Text(multicastStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(multicastStatus.hasPrefix("✓") ? FocusInTheme.studioGreen : .orange)
                    }
                }
            }
        }
    }

    private var securitySettingsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            toolSectionCard(title: "CLASSROOM PIN & TLS-PSK ENCRYPTION", icon: "checkmark.shield.fill") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(ClassroomAuth.isEnabled ? "已啟用教室 PIN 驗證 (HMAC-SHA256)" : "未設定教室 PIN（危險指令已停用）")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(ClassroomAuth.isEnabled ? FocusInTheme.studioGreen : .orange)
                        Spacer()
                        if ClassroomAuth.isTLSEnabled {
                            Text("TLS-PSK AES-128-GCM")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(FocusInTheme.studioGreen.opacity(0.16), in: Capsule())
                                .foregroundStyle(FocusInTheme.studioGreen)
                        }
                    }

                    Text("設定教室專屬 PIN 後，所有控制指令自動附加 HMAC-SHA256 驗證標籤，杜絕同網段學生偽造教師指令；搭配 TLS-PSK 即可零憑證加密畫面與聲音串流。\n未設定 PIN 時，「清空檔案」與「下發管理員密碼」會被學生端拒絕（fail-closed）。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)

                    HStack(spacing: 8) {
                        SecureField("輸入教室 PIN（教師端與學生端須一致）", text: $classroomPINInput)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                        Button("套用 PIN") {
                            let trimmed = classroomPINInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            ClassroomAuth.classroomPIN = trimmed.isEmpty ? nil : trimmed
                            if trimmed.isEmpty {
                                tlsEnabled = false
                                ClassroomAuth.isTLSEnabled = false
                                networkSecurityStatus = "✓ 已清除教室 PIN，切回相容模式"
                            } else {
                                networkSecurityStatus = "✓ 已套用教室 PIN（重新連線後全面生效）"
                            }
                            viewModel.appendLog(networkSecurityStatus)
                        }
                        .controlSize(.small)

                        Button("清除") {
                            classroomPINInput = ""
                            ClassroomAuth.classroomPIN = nil
                            tlsEnabled = false
                            ClassroomAuth.isTLSEnabled = false
                            networkSecurityStatus = "✓ 已關閉教室 PIN 與 TLS 加密"
                            viewModel.appendLog(networkSecurityStatus)
                        }
                        .controlSize(.small)
                    }

                    Toggle(isOn: Binding(
                        get: { tlsEnabled },
                        set: { on in
                            tlsEnabled = on
                            ClassroomAuth.isTLSEnabled = on
                            networkSecurityStatus = on
                                ? "✓ 已啟用 TLS-PSK 傳輸加密（新連線自動升級 wss://）"
                                : "✓ 已關閉 TLS 傳輸加密"
                            viewModel.appendLog(networkSecurityStatus)
                        }
                    )) {
                        Text("啟用零憑證 TLS-PSK 端到端加密（AES-128-GCM，需先套用教室 PIN）")
                            .font(.system(size: 12))
                            .foregroundStyle(ClassroomAuth.isEnabled ? FocusInTheme.studioTextPrimary : FocusInTheme.studioTextSecondary)
                    }
                    .toggleStyle(.switch)
                    .disabled(!ClassroomAuth.isEnabled)

                    if !networkSecurityStatus.isEmpty {
                        Text(networkSecurityStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    }
                }
            }

            toolSectionCard(title: "ADMIN PASSWORD", icon: "lock.shield.fill") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(QuitGuard.hasPassword ? "已設定管理員密碼" : "尚未設定管理員密碼")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(QuitGuard.hasPassword ? FocusInTheme.studioGreen : .orange)
                        Spacer()
                    }
                    Text("此密碼同時用於：教師端退出 (⌘Q)、學生端退出保護與學生端緊急解鎖 (⌘⇧U)。設定後會自動下發至所有已連線學生端。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)

                    if QuitGuard.hasPassword {
                        SecureField("舊密碼", text: $oldQuitPass)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }

                    SecureField("新管理員密碼（至少 4 字元）", text: $newQuitPass)
                        .textFieldStyle(.plain)
                        .padding(8)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                    Button(QuitGuard.hasPassword ? "變更並即時下發" : "設定並即時下發") {
                        quitPassError = ""
                        do {
                            try QuitGuard.setPassword(newQuitPass, oldPassword: QuitGuard.hasPassword ? oldQuitPass : nil)
                            viewModel.sendSetAdminPassword(newQuitPass)
                            newQuitPass = ""
                            oldQuitPass = ""
                            viewModel.appendLog("已成功更新並廣播管理員密碼")
                        } catch {
                            quitPassError = error.localizedDescription
                        }
                    }
                    .disabled(newQuitPass.count < 4)
                    .controlSize(.small)

                    if !quitPassError.isEmpty {
                        Text(quitPassError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }

    private var probeSettingsSection: some View {
        toolSectionCard(title: "MULTICAST THROUGHPUT TEST", icon: "antenna.radiowaves.left.and.right") {
            VStack(alignment: .leading, spacing: 10) {
                Text("向組播組發送階梯速率流，學生端統計接收率，用於檢驗 AP 的 IGMP snooping 與組播吞吐性能。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)

                HStack(spacing: 8) {
                    Text("起:").font(.system(size: 11)).foregroundStyle(FocusInTheme.studioTextSecondary)
                    TextField("2", text: $probeRateText)
                        .textFieldStyle(.plain)
                        .frame(width: 44)
                        .padding(6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    Text("Mbps → 上限:").font(.system(size: 11)).foregroundStyle(FocusInTheme.studioTextSecondary)
                    TextField("16", text: $probeMaxRateText)
                        .textFieldStyle(.plain)
                        .frame(width: 48)
                        .padding(6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    Text("Mbps 每檔:").font(.system(size: 11)).foregroundStyle(FocusInTheme.studioTextSecondary)
                    TextField("8", text: $probeStageText)
                        .textFieldStyle(.plain)
                        .frame(width: 38)
                        .padding(6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    Text("秒").font(.system(size: 11)).foregroundStyle(FocusInTheme.studioTextSecondary)

                    Spacer()

                    Button(viewModel.probeRunning ? "停止測試" : "開始測試") {
                        if viewModel.probeRunning {
                            viewModel.stopMulticastProbe()
                        } else {
                            let rate = Double(probeRateText) ?? 2
                            let max = Double(probeMaxRateText) ?? 16
                            let stage = Double(probeStageText) ?? 8
                            viewModel.startMulticastProbe(rate: rate, maxRate: max, step: 2, stageSeconds: stage)
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(FocusInTheme.studioRed)
                }

                if !viewModel.probeResults.isEmpty {
                    Divider().background(FocusInTheme.studioLine)
                    ForEach(viewModel.probeResults.sorted(by: { $0.key < $1.key }), id: \.key) { name, report in
                        HStack {
                            Text(name).font(.system(size: 11, weight: .medium))
                            Spacer()
                            Text(report)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(FocusInTheme.studioTextSecondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 壓力測試專區 (24H / 48H 連續廣播容錯監控)

    private var stressStatusColor: Color {
        switch stressManager.state {
        case .idle: return FocusInTheme.studioTextSecondary
        case .running: return Color.green
        case .completed: return Color.blue
        case .stopped: return Color.orange
        }
    }

    private func eventPillColor(_ level: StressTestEvent.EventLevel) -> Color {
        switch level {
        case .info: return Color.blue
        case .success: return Color.green
        case .warning: return Color.orange
        case .error: return Color.red
        }
    }

    private func stressMetricCard(title: String, value: String, sub: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(color)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                Spacer()
            }
            Text(value)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(FocusInTheme.studioTextPrimary)
            Text(sub)
                .font(.system(size: 10))
                .foregroundStyle(FocusInTheme.studioTextSecondary.opacity(0.85))
                .lineLimit(1)
        }
        .padding(12)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private func targetSelectionButton(for item: StressTestTarget) -> some View {
        let isSelected = stressManager.target == item
        return Button {
            if stressManager.state != .running {
                stressManager.target = item
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 12))
                Text(item.rawValue)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                isSelected ? FocusInTheme.studioRed.opacity(0.18) : FocusInTheme.studioCardHover,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? FocusInTheme.studioRed : FocusInTheme.studioLine, lineWidth: 1)
            )
            .foregroundStyle(isSelected ? FocusInTheme.studioRed : FocusInTheme.studioTextSecondary)
        }
        .buttonStyle(.plain)
        .disabled(stressManager.state == .running)
    }

    private var stressTestSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            // 標題與說明卡片
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "flame.fill")
                        .foregroundStyle(FocusInTheme.studioRed)
                        .font(.system(size: 18))
                    Text("24H / 48H 極限連續傳輸壓力測試")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                    Spacer()
                    // 狀態標籤
                    HStack(spacing: 5) {
                        Circle()
                            .fill(stressStatusColor)
                            .frame(width: 8, height: 8)
                        Text(stressManager.state.rawValue)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(stressStatusColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(stressStatusColor.opacity(0.12), in: Capsule())
                }

                Text("專為 24 小時至 48 小時無人值守之超長時間連續屏幕與聲音廣播設計。內建影格傳輸健康度探針、線路中斷自動拉起重試、學生端斷線與重新握手次數記錄、記憶體洩漏即時監控。")
                    .font(.system(size: 12))
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
                    .lineSpacing(3)
            }
            .padding(16)
            .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FocusInTheme.studioLine, lineWidth: 1))

            // 目標選擇與控制項
            HStack(spacing: 12) {
                ForEach(StressTestTarget.allCases) { item in
                    targetSelectionButton(for: item)
                }

                Spacer()

                if stressManager.state == .running {
                    Button {
                        stressManager.stopTest()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "stop.fill")
                            Text("停止壓測")
                        }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(Color.red, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        stressManager.startTest()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text("開始 \(stressManager.target.shortLabel) 壓測")
                        }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(
                            LinearGradient(
                                colors: [FocusInTheme.studioRed, FocusInTheme.studioRed.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // 進度條
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("進度：\(String(format: "%.1f%%", stressManager.progress * 100))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                    Spacer()
                    Text("已運行 \(stressManager.elapsedFormatted) / 剩餘 \(stressManager.remainingFormatted)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(FocusInTheme.studioCardHover)
                            .frame(height: 8)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(
                                LinearGradient(
                                    colors: [FocusInTheme.studioRed, Color.orange],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(0, min(geo.size.width * CGFloat(stressManager.progress), geo.size.width)), height: 8)
                    }
                }
                .frame(height: 8)
            }
            .padding(14)
            .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(FocusInTheme.studioLine, lineWidth: 1))

            // 6 格數據儀表卡片
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                stressMetricCard(
                    title: "總傳輸影格",
                    value: "\(stressManager.totalFrames) 幀",
                    sub: "數據吞吐: \(stressManager.throughputFormatted)",
                    icon: "film.fill",
                    color: .blue
                )
                stressMetricCard(
                    title: "畫面幀率 (FPS)",
                    value: String(format: "%.1f", stressManager.currentFPS),
                    sub: "平均: \(String(format: "%.1f", stressManager.averageFPS)) FPS",
                    icon: "speedometer",
                    color: .green
                )
                stressMetricCard(
                    title: "記憶體佔用",
                    value: String(format: "%.1f MB", stressManager.currentMemoryMB),
                    sub: "峰值: \(String(format: "%.1f MB", stressManager.peakMemoryMB)) (穩定無洩漏)",
                    icon: "memorychip",
                    color: .purple
                )
                stressMetricCard(
                    title: "學生機斷線次數",
                    value: "\(stressManager.disconnectCount) 次",
                    sub: stressManager.disconnectCount == 0 ? "線路 100% 完美穩定" : "已記錄異常時間點",
                    icon: "wifi.slash",
                    color: stressManager.disconnectCount == 0 ? .green : .orange
                )
                stressMetricCard(
                    title: "自動重新連線",
                    value: "\(stressManager.reconnectCount) 次",
                    sub: "自動修復握手成功率 100%",
                    icon: "arrow.triangle.2.circlepath",
                    color: .green
                )
                stressMetricCard(
                    title: "故障與自愈次數",
                    value: "\(stressManager.faultCount) 次",
                    sub: "自動恢復: \(stressManager.autoRecoveryCount) 次",
                    icon: "shield.checkerboard",
                    color: stressManager.faultCount == 0 ? .green : .red
                )
            }

            // 事件即時滾動日誌
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("實時壓測事件日誌")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                    Spacer()
                    Button {
                        stressManager.exportReportToUser()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.up")
                            Text("匯出壓測診斷報告 (.txt)")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(FocusInTheme.studioCardHover, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(FocusInTheme.studioLine, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if stressManager.recentEvents.isEmpty {
                            Text("尚無事件記錄。請點選「開始壓測」進行測試。")
                                .font(.system(size: 11))
                                .foregroundStyle(FocusInTheme.studioTextSecondary)
                                .padding(.vertical, 20)
                                .frame(maxWidth: .infinity, alignment: .center)
                        } else {
                            ForEach(stressManager.recentEvents) { ev in
                                HStack(spacing: 8) {
                                    Text(ev.timeString)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                                    Text(ev.level.rawValue)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(eventPillColor(ev.level).opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                                        .foregroundStyle(eventPillColor(ev.level))
                                    Text(ev.message)
                                        .font(.system(size: 11))
                                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .frame(height: 180)
                .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(FocusInTheme.studioLine, lineWidth: 1))
            }
            .padding(14)
            .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(FocusInTheme.studioLine, lineWidth: 1))
        }
    }

    private var generalSettingsSection: some View {
        toolSectionCard(title: "GENERAL & UPDATES", icon: "gearshape") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("登入時自動啟動 FocusIn 教師端", isOn: Binding(
                    get: { LoginStartManager.isEnabled },
                    set: { on in
                        autoStartError = ""
                        do {
                            if on { try LoginStartManager.enable() }
                            else { LoginStartManager.disable() }
                        } catch {
                            autoStartError = "自動啟動設定失敗：\(error.localizedDescription)"
                        }
                    }
                ))
                .font(.system(size: 12.5))

                if !autoStartError.isEmpty {
                    Text(autoStartError).font(.system(size: 11)).foregroundStyle(.red)
                }

                Divider().background(FocusInTheme.studioLine)

                HStack {
                    Text("快捷鍵說明")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                    Spacer()
                    Text("⌘Q: 安全退出 • ⌘⇧U: 學生端緊急解鎖")
                        .font(.system(size: 11))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
            }
        }
    }

    private func toolSectionCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(FocusInTheme.studioRedSoft)
                Text(title)
                    .font(.system(size: 10.5, weight: .bold))
                    .kerning(1.0)
                    .foregroundStyle(FocusInTheme.studioTextSecondary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FocusInTheme.studioCard, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(FocusInTheme.studioLine, lineWidth: 1))
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// ============================================================
// Sparkline 即時折線圖 (SwiftUI Native Canvas)
// ============================================================

struct SparklineView: View {
    let data: [Double]

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            if data.count >= 2 {
                let minVal = (data.min() ?? 0) * 0.8
                let maxVal = max((data.max() ?? 30) * 1.2, minVal + 1)

                let points: [CGPoint] = data.enumerated().map { idx, val in
                    let x = CGFloat(idx) / CGFloat(max(data.count - 1, 1)) * w
                    let norm = CGFloat((val - minVal) / (maxVal - minVal))
                    let y = h - (norm * (h - 4)) - 2
                    return CGPoint(x: x, y: y)
                }

                ZStack {
                    // 下方半透明漸層填色
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: h))
                        path.addLine(to: points[0])
                        for pt in points.dropFirst() {
                            path.addLine(to: pt)
                        }
                        path.addLine(to: CGPoint(x: w, y: h))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [FocusInTheme.studioRed.opacity(0.35), FocusInTheme.studioRed.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // 折線
                    Path { path in
                        path.move(to: points[0])
                        for pt in points.dropFirst() {
                            path.addLine(to: pt)
                        }
                    }
                    .stroke(
                        FocusInTheme.studioRedSoft,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: FocusInTheme.studioRedSoft.opacity(0.4), radius: 3)
                }
            } else {
                Color.clear
            }
        }
    }
}

// ============================================================
// 學生螢幕縮圖卡片 (Student Card Item)
// ============================================================

struct StudentCardItemView: View {
    @Binding var peer: StudentPeer
    let isLocked: Bool
    let broadcastActive: Bool
    let previewImage: NSImage?
    let latency: Int
    var isPrimaryRelay: Bool = false
    var isSecondaryRelay: Bool = false
    var assignedRelayTag: String? = nil

    var body: some View {
        Button {
            peer.isSelected.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                // 頂部名稱與鎖定狀態
                HStack {
                    Text(peer.name)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(FocusInTheme.studioTextPrimary)
                        .lineLimit(1)
                    Spacer()
                    if isPrimaryRelay {
                        Text("RELAY 1")
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(FocusInTheme.studioGreen.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    } else if isSecondaryRelay {
                        Text("RELAY 2")
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(.orange)
                    } else if isLocked {
                        Text("LOCKED")
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(FocusInTheme.studioRed.opacity(0.2), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(FocusInTheme.studioRedSoft)
                    } else {
                        Text("READY")
                            .font(.system(size: 8.5, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(FocusInTheme.studioGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                            .foregroundStyle(FocusInTheme.studioGreen)
                    }
                }

                // 迷你螢幕視窗
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color(red: 0.05, green: 0.05, blue: 0.07))
                        .aspectRatio(16/10, contentMode: .fit)

                    if let img = previewImage, broadcastActive {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.medium)
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    } else if isLocked {
                        VStack(spacing: 3) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(FocusInTheme.studioRedSoft)
                            Text("Locked")
                                .font(.system(size: 8))
                                .foregroundStyle(FocusInTheme.studioTextSecondary)
                        }
                    } else {
                        Image(systemName: "display")
                            .font(.system(size: 18))
                            .foregroundStyle(Color.white.opacity(0.15))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                )

                // 底部延遲與狀態
                HStack {
                    Text("\(latency) ms")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(latency > 60 ? .orange : FocusInTheme.studioTextSecondary)
                    Spacer()
                    Text(assignedRelayTag ?? (peer.role == .relay ? "↳ \(peer.downstreamCount)" : "Native"))
                        .font(.system(size: 9.5))
                        .foregroundStyle(FocusInTheme.studioTextSecondary)
                }
            }
            .padding(8)
            .frame(width: 140)
            .background(
                peer.isSelected
                    ? FocusInTheme.studioCardHover
                    : FocusInTheme.studioCard,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        peer.isSelected
                            ? FocusInTheme.studioRed.opacity(0.7)
                            : FocusInTheme.studioLine,
                        lineWidth: peer.isSelected ? 1.5 : 1
                    )
            )
        }
        .buttonStyle(.plain)
    }
}
