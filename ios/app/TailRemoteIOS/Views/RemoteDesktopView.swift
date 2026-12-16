import SwiftUI
import UIKit

struct RemoteDesktopView: View {
    @ObservedObject var client: TailBridgeClient
    let hostName: String
    let hostURL: String
    let initialDisplays: [DisplayInfo]
    let onDismiss: () -> Void

    @StateObject private var input: InputController
    @State private var displays: [DisplayInfo]
    @State private var selectedDisplayID: String = ""
    @State private var keyboardVisible: Bool = false
    @State private var hudVisible: Bool = true
    @State private var manualLaptopMode: Bool = false
    @State private var hingeState: DuoHingeState = DuoHingeState()
    @State private var lastContainerSize: CGSize = .zero
    @State private var showSettingsSheet: Bool = false
    @State private var showDiagnosticsSheet: Bool = false
    @State private var toastMessage: String?
    @State private var connectError: String?
    @State private var reverseControlPrompt: Bool = false
    @State private var isAutoUpgradingQuality: Bool = false
    @State private var lastAutoUpgradeAt: Date = .distantPast
    @Environment(\.scenePhase) private var scenePhase

    init(
        client: TailBridgeClient,
        hostName: String,
        hostURL: String,
        initialDisplays: [DisplayInfo],
        onDismiss: @escaping () -> Void
    ) {
        self.client = client
        self.hostName = hostName
        self.hostURL = hostURL
        self.initialDisplays = initialDisplays
        self.onDismiss = onDismiss
        self._input = StateObject(wrappedValue: InputController(bridge: client))
        self._displays = State(initialValue: initialDisplays)
    }

    var body: some View {
        // Outer GeometryReader captures real asymmetric safe area insets solely for HUD / dock padding.
        GeometryReader { safeGeo in
            let safeInsets = safeGeo.safeAreaInsets

            // Inner GeometryReader ignores safe area so VideoLayerView, TouchOverlayView, and LocalCursorView
            // share the 100% bit-identical full-screen coordinate space (zero vertical pointer offset!).
            GeometryReader { fullGeo in
                let duo = DuoLayoutMetrics.from(
                    geometry: fullGeo,
                    autoTabletopEnabled: client.preferences.autoDuoLaptopMode,
                    manualLaptopMode: manualLaptopMode
                )
                let topClearance = duo.topOcclusionClearance(baseSafeTop: safeInsets.top)

                ZStack {
                    Color.black

                    DuoHingeObserverView(hingeState: $hingeState)
                        .frame(width: 0, height: 0)

                    switch duo.posture {
                    case .tabletop(let topHeight, let hingeHeight, let bottomHeight):
                        laptopModeBody(
                            totalSize: fullGeo.size,
                            safeInsets: safeInsets,
                            topClearance: topClearance,
                            topHeight: topHeight,
                            hingeHeight: hingeHeight,
                            bottomHeight: bottomHeight
                        )
                    case .flat, .book:
                        flatModeBody(
                            size: fullGeo.size,
                            safeInsets: safeInsets,
                            topClearance: topClearance,
                            isUnfoldedWide: duo.isUnfoldedWide
                        )
                    }
                }
                .onChange(of: fullGeo.size) { newSize in
                    if lastContainerSize != .zero {
                        let dw = abs(newSize.width - lastContainerSize.width)
                        let dh = abs(newSize.height - lastContainerSize.height)
                        if dw > 60 || dh > 60 {
                            input.resetZoom()
                        }
                    }
                    lastContainerSize = newSize
                }
            }
            .ignoresSafeArea()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .task {
            await startOrReconnect(switchDirection: false)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                if client.sessionState.state == "connected" {
                    client.recoverVideoFromBackground()
                } else if client.sessionState.state == "disconnected" || client.sessionState.state == "failed" {
                    Task { await startOrReconnect(switchDirection: false) }
                }
            }
        }
        .onChange(of: client.sessionState) { ev in
            if ev.state == "failed" {
                if ev.errorCode == "reverse-control" {
                    reverseControlPrompt = true
                } else {
                    connectError = ev.error ?? "连接失败"
                }
            }
        }
        .onChange(of: client.linkStatusToast) { msg in
            if let msg, !msg.isEmpty {
                showToast(msg)
                client.linkStatusToast = nil
            }
        }
        .onChange(of: client.pathUpgradedToDirectCount) { _ in
            // When the live Tailscale link upgrades from DERP Relay -> Direct P2P (e.g. switching to 5G),
            // TailRemote's host encoder stays locked to relay resolution (1920x1200) and collapsed BWE
            // until a fresh offer resets it. Perform a single seamless fast reconnect (cooldown 15s).
            let now = Date()
            guard !isAutoUpgradingQuality,
                  now.timeIntervalSince(lastAutoUpgradeAt) > 15,
                  client.sessionState.state == "connected" else { return }
            isAutoUpgradingQuality = true
            lastAutoUpgradeAt = now
            showToast("已升级 P2P 直连，自动切换高清画质...")
            Task {
                try? await Task.sleep(nanoseconds: 600_000_000)
                await startOrReconnect(switchDirection: false)
                isAutoUpgradingQuality = false
            }
        }
        .onChange(of: client.pathSustainedRelayDowngradeCount) { _ in
            let now = Date()
            guard !isAutoUpgradingQuality,
                  now.timeIntervalSince(lastAutoUpgradeAt) > 15,
                  client.sessionState.state == "connected" else { return }
            isAutoUpgradingQuality = true
            lastAutoUpgradeAt = now
            showToast("持续中转中，自动降为流畅分辨率以降低延迟...")
            Task {
                await startOrReconnect(switchDirection: false)
                isAutoUpgradingQuality = false
            }
        }
        .onChange(of: client.mediaStallReconnectCount) { _ in
            let now = Date()
            guard !isAutoUpgradingQuality,
                  now.timeIntervalSince(lastAutoUpgradeAt) > 20,
                  client.sessionState.state == "connected" else { return }
            isAutoUpgradingQuality = true
            lastAutoUpgradeAt = now
            showToast("链路切换导致画面中断，正在自动重连...")
            Task {
                await startOrReconnect(switchDirection: false)
                isAutoUpgradingQuality = false
            }
        }
        .onDisappear {
            client.disconnectSession()
        }
        .sheet(isPresented: $showSettingsSheet) {
            SessionSettingsSheet(
                client: client,
                displays: displays,
                selectedDisplayID: $selectedDisplayID,
                onApplyAndReconnect: {
                    showSettingsSheet = false
                    Task { await startOrReconnect(switchDirection: false) }
                }
            )
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            ConnectionDiagnosticsSheet(
                hostName: hostName,
                stats: client.sessionStats,
                videoSize: client.videoSize,
                currentCodecPref: client.preferences.codec,
                currentResPref: client.preferences.resolution,
                activePhysicalInterface: client.activePhysicalInterface,
                smartFailoverActive: client.smartFailoverActive,
                directUDPBypassProxy: $client.preferences.directUDPBypassProxy,
                linkPolicy: $client.preferences.linkPolicy,
                onRebindAndReSTUN: {
                    client.triggerRebindAndReSTUN()
                    showToast("已重新绑定网卡并触发 STUN 打洞")
                },
                onSwitchToH264: {
                    client.preferences.codec = .h264
                    showDiagnosticsSheet = false
                    Task { await startOrReconnect(switchDirection: false) }
                },
                onSwitchTo1080p: {
                    client.preferences.resolution = .fhd1080
                    showDiagnosticsSheet = false
                    Task { await startOrReconnect(switchDirection: false) }
                },
                onCopiedRules: {
                    showToast("已复制代理直连放行规则")
                }
            )
        }
        .alert("方向冲突", isPresented: $reverseControlPrompt) {
            Button("切换控制方向") {
                Task { await startOrReconnect(switchDirection: true) }
            }
            Button("取消", role: .cancel) {
                onDismiss()
            }
        } message: {
            Text("另一台桌面设备正在反向控制这台主机，是否切换控制方向？")
        }
    }

    // MARK: - Flat / Unfolded Edge-to-Edge Mode

    private func flatModeBody(
        size: CGSize,
        safeInsets: EdgeInsets,
        topClearance: CGFloat,
        isUnfoldedWide: Bool
    ) -> some View {
        ZStack {
            VideoLayerView(
                webrtcSession: client.webrtcSession,
                videoSize: client.videoSize,
                zoomScale: input.zoomScale,
                zoomOffset: input.zoomOffset
            )
            .frame(width: size.width, height: size.height)

            TouchOverlayView(
                input: input,
                touchMode: client.preferences.touchMode,
                sensitivity: client.preferences.trackpadSensitivity,
                naturalScroll: client.preferences.naturalScroll,
                videoSize: client.videoSize,
                keyboardVisible: $keyboardVisible
            )
            .frame(width: size.width, height: size.height)

            if client.preferences.touchMode == .trackpad && client.firstFrameReady {
                let pt = input.cursorViewPoint(in: size, videoSize: client.videoSize)
                LocalCursorView(pressed: input.cursorPressed)
                    .position(pt)
                    .allowsHitTesting(false)
            }

            if !client.firstFrameReady {
                connectionOverlay
            }

            VStack(spacing: 0) {
                if hudVisible {
                    topHUDBar(inLaptopMode: false, isUnfoldedWide: isUnfoldedWide)
                        .padding(.leading, max(12, safeInsets.leading + 8))
                        .padding(.trailing, max(12, safeInsets.trailing + 8))
                        .padding(.top, max(8, topClearance + 4))
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.spring(response: 0.25)) { hudVisible = true }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .padding(.top, max(6, topClearance + 2))
                        Spacer()
                    }
                }

                Spacer()

                if let toast = toastMessage {
                    toastPill(toast)
                }

                if keyboardVisible {
                    shortcutKeyBar
                        .padding(.bottom, safeInsets.bottom)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if client.preferences.touchMode == .trackpad && client.firstFrameReady {
                    FloatingMouseDock(
                        input: input,
                        viewportSize: size,
                        videoSize: client.videoSize,
                        sensitivity: client.preferences.trackpadSensitivity,
                        onOpenKeyboard: { keyboardVisible = true }
                    )
                    .padding(.bottom, max(14, safeInsets.bottom + 4))
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - iPhone Duo Laptop / Tabletop Split Mode (Video Above Hinge, Trackpad Deck Below Hinge)

    private func laptopModeBody(
        totalSize: CGSize,
        safeInsets: EdgeInsets,
        topClearance: CGFloat,
        topHeight: CGFloat,
        hingeHeight: CGFloat,
        bottomHeight: CGFloat
    ) -> some View {
        let videoPaneSize = CGSize(width: totalSize.width, height: topHeight)

        return VStack(spacing: 0) {
            // TOP HALF (above hinge): pure unobstructed remote screen + compact HUD
            ZStack {
                Color.black

                VideoLayerView(
                    webrtcSession: client.webrtcSession,
                    videoSize: client.videoSize,
                    zoomScale: input.zoomScale,
                    zoomOffset: input.zoomOffset
                )

                // Allow direct taps / pinch zoom on the top screen itself
                TouchOverlayView(
                    input: input,
                    touchMode: .direct,
                    sensitivity: client.preferences.trackpadSensitivity,
                    naturalScroll: client.preferences.naturalScroll,
                    videoSize: client.videoSize,
                    keyboardVisible: .constant(false)
                )

                if client.firstFrameReady {
                    let pt = input.cursorViewPoint(in: videoPaneSize, videoSize: client.videoSize)
                    LocalCursorView(pressed: input.cursorPressed)
                        .position(pt)
                        .allowsHitTesting(false)
                }

                if !client.firstFrameReady {
                    connectionOverlay
                        .scaleEffect(0.9)
                }

                VStack {
                    if hudVisible {
                        topHUDBar(inLaptopMode: true, isUnfoldedWide: totalSize.width >= 600)
                            .padding(.leading, max(10, safeInsets.leading + 6))
                            .padding(.trailing, max(10, safeInsets.trailing + 6))
                            .padding(.top, max(6, topClearance + 2))
                    } else {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(.spring(response: 0.25)) { hudVisible = true }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            Spacer()
                        }
                        .padding(.top, max(4, topClearance + 2))
                    }
                    Spacer()
                    if let toast = toastMessage {
                        toastPill(toast)
                    }
                }
            }
            .frame(width: totalSize.width, height: topHeight)
            .clipped()

            // HINGE CREASE REGION
            Rectangle()
                .fill(Color(white: 0.08))
                .frame(width: totalSize.width, height: max(1, hingeHeight))

            // BOTTOM HALF (below hinge): MacBook-style precision trackpad + shortcut bar + mouse buttons
            VStack(spacing: 8) {
                shortcutKeyBar

                if !keyboardVisible {
                    ZStack {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color(white: 0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
                            )

                        VStack(spacing: 4) {
                            Image(systemName: "hand.draw")
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.18))
                            Text(hingeState.isPartiallyOpen ? "iPhone Duo 笔记本触控板（\(hingeState.statusLabel)）" : "精密触控板 · 单指移动 / 轻点左键 / 双指右键与滚动")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.28))
                        }
                        .allowsHitTesting(false)

                        TouchOverlayView(
                            input: input,
                            touchMode: .trackpad,
                            sensitivity: client.preferences.trackpadSensitivity * 1.15,
                            naturalScroll: client.preferences.naturalScroll,
                            videoSize: client.videoSize,
                            referenceViewportSize: videoPaneSize,
                            keyboardVisible: $keyboardVisible
                        )
                    }
                    .padding(.horizontal, max(12, safeInsets.leading + 8))

                    DuoDeckMouseButtons(
                        input: input,
                        viewportSize: videoPaneSize,
                        videoSize: client.videoSize,
                        sensitivity: client.preferences.trackpadSensitivity,
                        onToggleKeyboard: { keyboardVisible.toggle() }
                    )
                    .padding(.horizontal, max(12, safeInsets.leading + 8))
                    .padding(.bottom, max(8, safeInsets.bottom))
                } else {
                    // Hidden keyboard responder remains active while soft keyboard occupies bottom half
                    TouchOverlayView(
                        input: input,
                        touchMode: .trackpad,
                        sensitivity: client.preferences.trackpadSensitivity,
                        naturalScroll: client.preferences.naturalScroll,
                        videoSize: client.videoSize,
                        keyboardVisible: $keyboardVisible
                    )
                    .frame(height: 1)
                    Spacer(minLength: 0)
                }
            }
            .frame(width: totalSize.width, height: bottomHeight)
            .background(Color(white: 0.06))
        }
    }

    private func toastPill(_ toast: String) -> some View {
        Text(toast)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 10)
            .transition(.opacity)
    }

    private func topHUDBar(inLaptopMode: Bool, isUnfoldedWide: Bool) -> some View {
        HStack(spacing: isUnfoldedWide ? 10 : 6) {
            Button {
                client.disconnectSession()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .frame(width: 32, height: 32)
                    .background(Color.red.opacity(0.25), in: Circle())
                    .foregroundStyle(.white)
            }

            Button {
                showDiagnosticsSheet = true
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(hostName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        // Live P2P vs DERP Relay indicator badge!
                        HStack(spacing: 3) {
                            Circle()
                                .fill(client.sessionStats.direct ? Color.green : (client.sessionStats.isRelay ? Color.orange : Color.gray))
                                .frame(width: 6, height: 6)
                            Text(client.sessionStats.pathPillText)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            (client.sessionStats.direct ? Color.green : (client.sessionStats.isRelay ? Color.orange : Color.white))
                                .opacity(0.24),
                            in: Capsule()
                        )
                        .foregroundStyle(.white)

                        if inLaptopMode {
                            Text("Duo")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.blue.opacity(0.35), in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    if client.preferences.showStatsHUD && client.firstFrameReady {
                        let codec = client.sessionStats.codec.isEmpty ? "RTC" : client.sessionStats.codec
                        let rtxTag = client.sessionStats.rtxRecovered > 0 ? " · 补\(client.sessionStats.rtxRecovered)" : ""
                        let lossTag = client.sessionStats.packetsLost > 0 ? " · 丢\(client.sessionStats.packetsLost)" : ""
                        Text("\(codec) · \(Int(client.sessionStats.fps))fps · \(client.sessionStats.bitrateLabel)\(rtxTag)\(lossTag)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if input.zoomScale > 1.05 {
                hudIconButton(systemName: "arrow.down.right.and.arrow.up.left") {
                    withAnimation(.spring(response: 0.25)) {
                        input.resetZoom()
                    }
                }
            }

            // Toggle iPhone Duo Laptop / Split Trackpad Mode manually anytime
            hudIconButton(
                systemName: "laptopcomputer",
                highlighted: inLaptopMode
            ) {
                withAnimation(.spring(response: 0.28)) {
                    manualLaptopMode.toggle()
                    input.resetZoom()
                }
                showToast(manualLaptopMode ? "已开启笔记本分屏触控板" : "已恢复全屏画面")
            }

            if !inLaptopMode {
                hudIconButton(
                    systemName: client.preferences.touchMode == .trackpad ? "cursorarrow.motionlines" : "hand.tap",
                    highlighted: client.preferences.touchMode == .trackpad
                ) {
                    client.preferences.touchMode = client.preferences.touchMode == .trackpad ? .direct : .trackpad
                    showToast(client.preferences.touchMode == .trackpad ? "已切换：触控板模式" : "已切换：直触模式")
                }
            }

            hudIconButton(
                systemName: client.preferences.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                highlighted: client.preferences.audioEnabled
            ) {
                client.preferences.audioEnabled.toggle()
                client.setAudioMuted(!client.preferences.audioEnabled)
            }

            hudIconButton(systemName: "keyboard", highlighted: keyboardVisible) {
                keyboardVisible.toggle()
            }

            Menu {
                Button {
                    Task { await sendLocalClipboardToHost() }
                } label: {
                    Label("发送 iPhone 剪贴板到电脑", systemImage: "doc.on.clipboard")
                }
                Button {
                    Task { await pullHostClipboardToLocal() }
                } label: {
                    Label("拉取电脑剪贴板到 iPhone", systemImage: "arrow.down.doc")
                }
                Divider()
                Button {
                    client.requestKeyframe()
                    showToast("已请求刷新画面关键帧")
                } label: {
                    Label("刷新画面（Keyframe）", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .font(.subheadline)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.14), in: Circle())
                    .foregroundStyle(.white)
            }

            hudIconButton(systemName: "slider.horizontal.3") {
                showSettingsSheet = true
            }

            hudIconButton(systemName: "chevron.up") {
                withAnimation(.spring(response: 0.25)) { hudVisible = false }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func hudIconButton(systemName: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.subheadline)
                .frame(width: 32, height: 32)
                .background(highlighted ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.14), in: Circle())
                .foregroundStyle(.white)
        }
    }

    private var connectionOverlay: some View {
        VStack(spacing: 16) {
            if let err = connectError {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 38))
                    .foregroundStyle(.orange)
                Text("连接中断")
                    .font(.headline)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                HStack(spacing: 12) {
                    Button("返回") {
                        client.disconnectSession()
                        onDismiss()
                    }
                    .buttonStyle(.bordered)

                    Button("重试") {
                        Task { await startOrReconnect(switchDirection: false) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView()
                    .controlSize(.large)
                Text("正在通过应用内 Tailscale 连接 \(hostName)...")
                    .font(.subheadline.weight(.medium))
                Text(client.sessionState.state == "connected" ? "WebRTC 已连通，等待首个视频关键帧..." : "正在进行 P2P ICE / DTLS 握手")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }

    private var shortcutKeyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                modifierChip("⌘", mask: .meta)
                modifierChip("⌃", mask: .control)
                modifierChip("⌥", mask: .alt)
                modifierChip("⇧", mask: .shift)

                Divider().frame(height: 22)

                keyChip("Esc", code: "Escape")
                keyChip("Tab", code: "Tab")
                keyChip("←", code: "ArrowLeft")
                keyChip("↑", code: "ArrowUp")
                keyChip("↓", code: "ArrowDown")
                keyChip("→", code: "ArrowRight")
                keyChip("Del", code: "Delete")
                keyChip("Home", code: "Home")
                keyChip("End", code: "End")
                keyChip("PgUp", code: "PageUp")
                keyChip("PgDn", code: "PageDown")

                Divider().frame(height: 22)

                Button {
                    keyboardVisible.toggle()
                } label: {
                    Image(systemName: keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
    }

    private func modifierChip(_ title: String, mask: ModifierMask) -> some View {
        let active = input.latchedModifiers.contains(mask)
        return Button {
            input.toggleModifier(mask)
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 36)
                .padding(.vertical, 7)
                .background(active ? Color.accentColor : Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
        }
    }

    private func keyChip(_ title: String, code: String) -> some View {
        Button {
            input.tapKey(code: code)
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .frame(minWidth: 34)
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
        }
    }

    private func startOrReconnect(switchDirection: Bool) async {
        connectError = nil
        if !client.nodeStatus.isRunning {
            let ready = await client.waitUntilNodeRunning(timeoutSeconds: 10.0)
            guard ready else {
                connectError = "应用内 Tailscale 尚未连接就绪，请返回稍等片刻后重试"
                return
            }
        }
        if displays.isEmpty {
            if let hs = try? await client.fetchHostStatus(hostURL: hostURL) {
                displays = hs.displays
            }
        }
        if selectedDisplayID.isEmpty {
            selectedDisplayID = displays.first(where: \.primary)?.id ?? displays.first?.id ?? ""
        }
        do {
            try await client.connectSession(
                hostURL: hostURL,
                displayID: selectedDisplayID,
                switchDirection: switchDirection
            )
        } catch {
            connectError = error.localizedDescription
        }
    }

    private func sendLocalClipboardToHost() async {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast("iPhone 剪贴板为空")
            return
        }
        do {
            try await client.pushLocalClipboard(hostURL: hostURL, text: text)
            showToast("已同步剪贴板到电脑")
        } catch {
            showToast("发送剪贴板失败")
        }
    }

    private func pullHostClipboardToLocal() async {
        do {
            let text = try await client.pullRemoteClipboard(hostURL: hostURL)
            UIPasteboard.general.string = text
            showToast("已复制到 iPhone 剪贴板")
        } catch {
            showToast("拉取剪贴板失败")
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastMessage == text {
                withAnimation { toastMessage = nil }
            }
        }
    }
}

/// Hardware-style Left / Middle / Right click bar for iPhone Duo Laptop Mode bottom deck.
struct DuoDeckMouseButtons: View {
    @ObservedObject var input: InputController
    let viewportSize: CGSize
    let videoSize: CGSize
    let sensitivity: Double
    let onToggleKeyboard: () -> Void

    @State private var leftHeld = false
    @State private var midHeld = false
    @State private var rightHeld = false
    @State private var lastDragLocation: CGPoint?

    var body: some View {
        HStack(spacing: 10) {
            deckButton(title: "左键（按住可拖拽）", buttonCode: 0, held: $leftHeld)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)

            deckButton(title: "中键", buttonCode: 1, held: $midHeld)
                .frame(width: 72, height: 44)

            deckButton(title: "右键", buttonCode: 2, held: $rightHeld)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44)

            Button(action: onToggleKeyboard) {
                Image(systemName: "keyboard")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 52, height: 44)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)
            }
        }
    }

    private func deckButton(title: String, buttonCode: UInt8, held: Binding<Bool>) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                held.wrappedValue ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.14),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !held.wrappedValue {
                            held.wrappedValue = true
                            lastDragLocation = value.location
                            input.mouseDown(button: buttonCode)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } else if let prev = lastDragLocation {
                            let dx = value.location.x - prev.x
                            let dy = value.location.y - prev.y
                            lastDragLocation = value.location
                            let frame = InputController.videoFrame(
                                in: viewportSize,
                                videoSize: videoSize,
                                zoomScale: input.zoomScale,
                                zoomOffset: input.zoomOffset
                            )
                            input.moveCursorByTrackpadDelta(dx: dx, dy: dy, frameSize: frame.size, sensitivity: sensitivity)
                        }
                    }
                    .onEnded { _ in
                        held.wrappedValue = false
                        lastDragLocation = nil
                        input.mouseUp(button: buttonCode)
                    }
            )
    }
}

/// Live connection diagnostics sheet showing P2P vs DERP Relay path, RTT, bitrate,
/// packet loss, RTX recoveries, and one-tap proxy bypass rules to unlock direct P2P.
struct ConnectionDiagnosticsSheet: View {
    let hostName: String
    let stats: SessionStats
    let videoSize: CGSize
    let currentCodecPref: CodecPreference
    let currentResPref: ResolutionPreset
    let activePhysicalInterface: String
    let smartFailoverActive: Bool
    @Binding var directUDPBypassProxy: Bool
    @Binding var linkPolicy: NetworkLinkPolicy
    let onRebindAndReSTUN: () -> Void
    let onSwitchToH264: () -> Void
    let onSwitchTo1080p: () -> Void
    let onCopiedRules: () -> Void

    @Environment(\.dismiss) private var dismiss

    private let proxyBypassRules = """
    DOMAIN-SUFFIX,tailscale.com,DIRECT
    DOMAIN-SUFFIX,tailscale.io,DIRECT
    DST-PORT,3478,DIRECT
    DST-PORT,41641,DIRECT
    """

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Label(
                            stats.direct ? "P2P 点对点直连" : (stats.isRelay ? "DERP 中转 (\(stats.relayCode))" : "正在探测链路..."),
                            systemImage: stats.direct ? "bolt.horizontal.circle.fill" : "arrow.triangle.branch"
                        )
                        .foregroundStyle(stats.direct ? .green : .orange)
                        Spacer()
                        if stats.rttMs > 0 {
                            Text("\(Int(stats.rttMs.rounded())) ms")
                                .font(.system(.subheadline, design: .monospaced).bold())
                        }
                    }
                    if let ep = stats.endpoint, !ep.isEmpty {
                        LabeledContent("直连端点", value: ep)
                    }
                    if !activePhysicalInterface.isEmpty {
                        let ifLabel = activePhysicalInterface.hasPrefix("en")
                            ? "\(activePhysicalInterface) (Wi-Fi)"
                            : (smartFailoverActive ? "\(activePhysicalInterface) (5G 智能优选)" : "\(activePhysicalInterface) (蜂窝)")
                        LabeledContent("当前物理网卡", value: ifLabel)
                    }
                    LabeledContent("ICE / WebRTC", value: "\(stats.iceState) / \(stats.connState)")
                    Toggle("UDP 打洞绕过代理直出（即时重绑）", isOn: $directUDPBypassProxy)
                    Picker("无线链路策略", selection: $linkPolicy) {
                        ForEach(NetworkLinkPolicy.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .disabled(!directUDPBypassProxy)
                    Button {
                        onRebindAndReSTUN()
                    } label: {
                        Label("立即重新打洞（Rebind + ReSTUN）", systemImage: "antenna.radiowaves.left.and.right")
                    }
                } header: {
                    Text("Tailscale 实时链路")
                } footer: {
                    Text(directUDPBypassProxy
                         ? "当前已开启：UDP 打洞与 P2P 走物理网卡（Wi-Fi 走 en0，无 Wi-Fi 走蜂窝），TCP 控制面仍走系统代理。若连接海外主机希望走代理可关闭。"
                         : "当前已关闭：Tailscale UDP 也交回系统/代理路由，适合连接海外主机；若连国内主机想 P2P 直连请开启。")
                }

                Section("视频流实时指标（libwebrtc）") {
                    LabeledContent("当前编码", value: stats.codec.isEmpty ? "-" : stats.codec)
                    if !stats.hostTransportBackend.isEmpty {
                        let backendLabel = stats.hostTransportBackend == "tailcore"
                            ? "tailcore (Rust)"
                            : stats.hostTransportBackend
                        LabeledContent("主机媒体引擎", value: stats.hostEncoder.isEmpty ? backendLabel : "\(backendLabel) · \(stats.hostEncoder)")
                    }
                    if stats.hostTransportBackend == "tailcore" || stats.hostFecPacketsSent > 0 || stats.hostFecOverheadPct > 0 {
                        let fecLabel = stats.hostFecOverheadPct > 0 || stats.hostFecPacketsSent > 0
                            ? "\(stats.hostFecOverheadPct)% 冗余 · 已发 \(stats.hostFecPacketsSent) 包"
                            : "待机（0% · 局域网零开销）"
                        LabeledContent("FEC 前向纠错", value: fecLabel)
                    }
                    if videoSize.width > 0 && videoSize.height > 0 {
                        LabeledContent("实际分辨率", value: "\(Int(videoSize.width)) × \(Int(videoSize.height))")
                    }
                    LabeledContent("实时帧率 / 码率", value: "\(Int(stats.fps)) fps · \(stats.bitrateLabel)")
                    LabeledContent("累计帧 / 关键帧", value: "\(stats.framesReceived) / \(stats.keyframesReceived)")
                    LabeledContent("丢包 / NACK / PLI", value: "\(stats.packetsLost) / \(stats.nackCount) / \(stats.pliCount)")
                    if stats.jitterBufferDelayMs > 0 {
                        LabeledContent("JitterBuffer 缓冲延迟", value: String(format: "%.1f ms", stats.jitterBufferDelayMs))
                    }
                }

                if stats.isRelay {
                    Section("如何从「中转」升级到「P2P 直连」？") {
                        Text("检测到当前正在走海外 DERP 中转（高延迟会压低码率并加重画面变化时的压缩伪影）。如果你手机开着 Surge / Shadowrocket / Clash / Loon / Sing-box，请在分流规则顶部加入以下直连规则，即可在不关代理的前提下打通直连：")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text(proxyBypassRules)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)

                        Button {
                            UIPasteboard.general.string = proxyBypassRules
                            onCopiedRules()
                        } label: {
                            Label("一键复制代理直连放行规则", systemImage: "doc.on.doc")
                        }
                    }
                }

                Section("画质排障快捷操作") {
                    if currentResPref != .fhd1080 {
                        Button {
                            onSwitchTo1080p()
                        } label: {
                            Label("降到 1920×1200 并重连（大幅减少中转压缩伪影）", systemImage: "sparkles.tv")
                        }
                    }
                    if currentCodecPref != .h264 {
                        Button {
                            onSwitchToH264()
                        } label: {
                            Label("切换到 H.264 编码重连对比", systemImage: "film")
                        }
                    }
                }
            }
            .navigationTitle("\(hostName) · 链路诊断")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Crisp local cursor matching TailRemote's responsive mobile pointer feel.
struct LocalCursorView: View {
    let pressed: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(pressed ? Color.accentColor.opacity(0.42) : Color.white.opacity(0.18))
                .frame(width: pressed ? 26 : 18, height: pressed ? 26 : 18)
            Circle()
                .stroke(Color.black.opacity(0.85), lineWidth: 2)
                .frame(width: 11, height: 11)
            Circle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: 9, height: 9)
            Circle()
                .fill(pressed ? Color.accentColor : Color.white)
                .frame(width: 3, height: 3)
        }
        .animation(.easeOut(duration: 0.08), value: pressed)
    }
}

/// TailRemote-inspired floating mouse dock: tap Left/Right click, or hold-and-slide for 1-handed drag.
struct FloatingMouseDock: View {
    @ObservedObject var input: InputController
    let viewportSize: CGSize
    let videoSize: CGSize
    let sensitivity: Double
    let onOpenKeyboard: () -> Void

    @State private var leftHeld = false
    @State private var rightHeld = false
    @State private var lastDragLocation: CGPoint?

    var body: some View {
        HStack(spacing: 10) {
            mouseButton(title: "左键 · 按住拖动", buttonCode: 0, held: $leftHeld)
                .frame(width: 132, height: 42)

            mouseButton(title: "右键", buttonCode: 2, held: $rightHeld)
                .frame(width: 74, height: 42)

            Button(action: onOpenKeyboard) {
                Image(systemName: "keyboard")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 42)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .foregroundStyle(.white)
            }
        }
        .padding(6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }

    private func mouseButton(title: String, buttonCode: UInt8, held: Binding<Bool>) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                held.wrappedValue ? Color.accentColor.opacity(0.75) : Color.white.opacity(0.16),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !held.wrappedValue {
                            held.wrappedValue = true
                            lastDragLocation = value.location
                            input.mouseDown(button: buttonCode)
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } else if let prev = lastDragLocation {
                            let dx = value.location.x - prev.x
                            let dy = value.location.y - prev.y
                            lastDragLocation = value.location
                            let frame = InputController.videoFrame(
                                in: viewportSize,
                                videoSize: videoSize,
                                zoomScale: input.zoomScale,
                                zoomOffset: input.zoomOffset
                            )
                            input.moveCursorByTrackpadDelta(dx: dx, dy: dy, frameSize: frame.size, sensitivity: sensitivity)
                        }
                    }
                    .onEnded { _ in
                        held.wrappedValue = false
                        lastDragLocation = nil
                        input.mouseUp(button: buttonCode)
                    }
            )
    }
}
