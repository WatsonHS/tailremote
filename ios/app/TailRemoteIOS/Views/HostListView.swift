import SwiftUI

struct HostListView: View {
    @ObservedObject var client: TailBridgeClient
    let onConnectHost: (_ name: String, _ url: String, _ displays: [DisplayInfo]) -> Void

    @State private var showManualSheet = false
    @State private var showNodeInfoSheet = false
    @State private var manualName = ""
    @State private var manualAddress = ""
    @State private var wakeMessage: String?

    private var tailRemoteHosts: [DiscoveredHost] {
        client.discoveredHosts.filter { $0.tailRemoteAvailable }
    }

    private var otherPeers: [DiscoveredHost] {
        client.discoveredHosts.filter { !$0.tailRemoteAvailable }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let isWide = geo.size.width >= 600
                if isWide {
                    wideUnfoldedBody
                } else {
                    compactListBody
                }
            }
            .navigationTitle("主机列表")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showNodeInfoSheet = true
                    } label: {
                        Image(systemName: "network")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await client.refreshHosts() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(client.isDiscovering)

                    Button {
                        showManualSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showManualSheet) {
                manualHostSheet
            }
            .sheet(isPresented: $showNodeInfoSheet) {
                nodeInfoSheet
            }
            .alert("唤醒请求", isPresented: Binding(
                get: { wakeMessage != nil },
                set: { if !$0 { wakeMessage = nil } }
            )) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(wakeMessage ?? "")
            }
            .task {
                if client.nodeStatus.isRunning && !client.isDiscovering && tailRemoteHosts.isEmpty {
                    await client.refreshHosts()
                }
            }
        }
    }

    // MARK: - iPhone Duo Unfolded / iPad Wide 2-Column Adaptive Grid

    private var wideUnfoldedBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                nodeStatusBanner
                    .padding()
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("可用主机（TailRemote）")
                            .font(.headline)
                        if client.isDiscovering {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }

                    if client.isDiscovering && tailRemoteHosts.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("正在扫描 Tailnet 中的 TailRemote 主机...")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    } else if tailRemoteHosts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("暂未自动发现运行中的 TailRemote 主机")
                                .font(.subheadline.weight(.medium))
                            Text("请确认电脑已启动 TailRemote 并开启了 Tailscale HTTPS，或点击右上角 + 手动添加主机。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 14) {
                            ForEach(tailRemoteHosts) { host in
                                Button {
                                    onConnectHost(host.name, host.url, host.displays ?? [])
                                } label: {
                                    hostRow(host)
                                        .padding(14)
                                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if !client.manualHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("收藏 / 手动主机")
                            .font(.headline)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 12) {
                            ForEach(client.manualHosts) { saved in
                                Button {
                                    onConnectHost(saved.name, saved.url, [])
                                } label: {
                                    HStack {
                                        Image(systemName: "bookmark.fill")
                                            .foregroundStyle(.blue)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(saved.name).font(.headline)
                                            Text(saved.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "play.circle.fill")
                                            .font(.title3)
                                            .foregroundStyle(.blue)
                                    }
                                    .padding(14)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        client.manualHosts.removeAll { $0.id == saved.id }
                                    } label: {
                                        Label("删除收藏", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }

                if !otherPeers.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Tailnet 其他设备")
                            .font(.headline)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 10) {
                            ForEach(otherPeers) { peer in
                                otherPeerRow(peer)
                                    .padding(12)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                            }
                        }
                    }
                }

                if let err = client.discoveryError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable {
            await client.refreshHosts()
        }
    }

    // MARK: - Folded Cover Screen / Compact Single-Column List

    private var compactListBody: some View {
        List {
            Section {
                nodeStatusBanner
            }

            Section {
                if client.isDiscovering && tailRemoteHosts.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("正在扫描 Tailnet 中的 TailRemote 主机...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else if tailRemoteHosts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("暂未自动发现运行中的 TailRemote 主机")
                            .font(.subheadline.weight(.medium))
                        Text("请确认电脑已启动 TailRemote 并开启了 Tailscale HTTPS，或点击右上角 + 手动输入机器地址。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    ForEach(tailRemoteHosts) { host in
                        Button {
                            onConnectHost(host.name, host.url, host.displays ?? [])
                        } label: {
                            hostRow(host)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                HStack {
                    Text("可用主机（TailRemote）")
                    Spacer()
                    if client.isDiscovering {
                        ProgressView().controlSize(.mini)
                    }
                }
            }

            if !client.manualHosts.isEmpty {
                Section("收藏 / 手动主机") {
                    ForEach(client.manualHosts) { saved in
                        Button {
                            onConnectHost(saved.name, saved.url, [])
                        } label: {
                            HStack {
                                Image(systemName: "bookmark.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(saved.name)
                                        .font(.headline)
                                    Text(saved.url)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { idx in
                        client.manualHosts.remove(atOffsets: idx)
                    }
                }
            }

            if !otherPeers.isEmpty {
                Section("Tailnet 其他设备") {
                    ForEach(otherPeers) { peer in
                        otherPeerRow(peer)
                    }
                }
            }

            if let err = client.discoveryError {
                Section {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .refreshable {
            await client.refreshHosts()
        }
    }

    private var nodeStatusBanner: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((client.nodeStatus.isRunning ? Color.green : Color.orange).opacity(0.16))
                    .frame(width: 40, height: 40)
                if client.nodeStatus.isRunning {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(client.nodeStatus.selfName.isEmpty ? "应用内 Tailscale" : client.nodeStatus.selfName)
                        .font(.subheadline.weight(.semibold))
                    Text(client.nodeStatus.isRunning ? "独立代理 · 无系统 VPN" : "静默重连中...")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((client.nodeStatus.isRunning ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                        .foregroundStyle(client.nodeStatus.isRunning ? .green : .orange)
                }
                if client.nodeStatus.isRunning {
                    Text("\(client.nodeStatus.primaryIP)  ·  \(client.nodeStatus.tailnetName.isEmpty ? client.nodeStatus.loginName : client.nodeStatus.tailnetName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("正在后台拉起应用内 Tailscale 节点，稍候片刻即可直接点击连接...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private func hostRow(_ host: DiscoveredHost) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.blue.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: host.osSymbol)
                    .font(.title3)
                    .foregroundStyle(.blue)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.headline)
                        .lineLimit(1)
                    if host.supportsHEVC {
                        Text("HEVC")
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.purple)
                    }
                }

                HStack(spacing: 6) {
                    Text(host.tailscaleIP)
                    Text("·")
                    Text(host.pathBadge)
                        .foregroundStyle(host.isDirect ? .green : .orange)
                    if host.probeLatencyMs > 0 {
                        Text("·")
                        Text("\(host.probeLatencyMs)ms")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

                if let displays = host.displays, !displays.isEmpty {
                    Text("\(displays.count) 个显示器 · \(displays.first(where: \.primary)?.resolutionLabel ?? displays[0].resolutionLabel)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Image(systemName: "play.circle.fill")
                .font(.title2)
                .foregroundStyle(.blue)
        }
        .padding(.vertical, 4)
    }

    private func otherPeerRow(_ peer: DiscoveredHost) -> some View {
        HStack(spacing: 12) {
            Image(systemName: peer.osSymbol)
                .foregroundStyle(peer.online ? .secondary : .tertiary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .font(.subheadline)
                    .foregroundStyle(peer.online ? .primary : .secondary)
                    .lineLimit(1)
                Text("\(peer.tailscaleIP) · \(peer.os.isEmpty ? "unknown" : peer.os) · \(peer.online ? "在线（未检测到 TailRemote）" : "离线")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if peer.online, let err = peer.probeError, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if peer.online && !peer.url.isEmpty {
                Button("尝试连接") {
                    onConnectHost(peer.name, peer.url, [])
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var manualHostSheet: some View {
        NavigationStack {
            Form {
                Section("目标主机") {
                    TextField("备注名（如 MacBook Pro）", text: $manualName)
                    TextField("机器名 / xxx.ts.net / https://...:7443", text: $manualAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                Section {
                    Text("支持直接填 Tailscale 机器短名（例如 mac-studio）、MagicDNS 域名（mac-studio.tailxxxx.ts.net）或完整 URL。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("添加主机")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showManualSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并连接") {
                        let addr = manualAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !addr.isEmpty else { return }
                        let label = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let finalName = label.isEmpty ? addr : label
                        let item = SavedManualHost(name: finalName, url: addr)
                        if !client.manualHosts.contains(where: { $0.url == item.url }) {
                            client.manualHosts.insert(item, at: 0)
                        }
                        showManualSheet = false
                        manualName = ""
                        manualAddress = ""
                        onConnectHost(item.name, item.url, [])
                    }
                    .disabled(manualAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var nodeInfoSheet: some View {
        NavigationStack {
            List {
                Section("应用内 Tailscale 节点") {
                    LabeledContent("状态", value: client.nodeStatus.state)
                    LabeledContent("节点名", value: client.nodeStatus.selfName)
                    LabeledContent("Tailscale IP", value: client.nodeStatus.primaryIP)
                    LabeledContent("MagicDNS", value: client.nodeStatus.selfDNSName)
                    if !client.nodeStatus.loginName.isEmpty {
                        LabeledContent("账号", value: client.nodeStatus.loginName)
                    }
                }

                Section {
                    Toggle("UDP 打洞绕过代理直出", isOn: $client.preferences.directUDPBypassProxy)
                    Picker("无线链路策略", selection: $client.preferences.linkPolicy) {
                        ForEach(NetworkLinkPolicy.allCases) { p in
                            Text(p.title).tag(p)
                        }
                    }
                    .disabled(!client.preferences.directUDPBypassProxy)
                } header: {
                    Text("网络与链路优选（即时生效）")
                } footer: {
                    Text("「智能优选」平时优先走 Wi-Fi 省流量；当 Wi-Fi 持续走高延迟中转或卡顿丢包时，应用内自动唤醒蜂窝网卡将 UDP 切到 5G 直连（无需关闭系统 Wi-Fi），若 5G 仍不能直连则自动切回 Wi-Fi；若主机在海外希望全程走代理，请关闭「UDP 直出」。")
                }

                Section("串流默认设置") {
                    Picker("帧率", selection: $client.preferences.fps) {
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    Picker("视频编码", selection: $client.preferences.codec) {
                        ForEach(CodecPreference.allCases) { c in
                            Text(c.title).tag(c)
                        }
                    }
                    Toggle("远程音频", isOn: $client.preferences.audioEnabled)
                    Toggle("省流模式 (3 Mbps)", isOn: $client.preferences.dataSaver)
                    Toggle("默认触控板模式", isOn: Binding(
                        get: { client.preferences.touchMode == .trackpad },
                        set: { client.preferences.touchMode = $0 ? .trackpad : .direct }
                    ))
                    Toggle("iPhone Duo 半折自动笔记本模式", isOn: $client.preferences.autoDuoLaptopMode)
                }

                if !client.logs.isEmpty {
                    Section("运行日志（最近 \(client.logs.count) 条）") {
                        ForEach(Array(client.logs.suffix(25).reversed().enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        showNodeInfoSheet = false
                        Task { await client.logoutNode() }
                    } label: {
                        Label("退出当前 Tailscale 账号", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            }
            .navigationTitle("节点与设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showNodeInfoSheet = false }
                }
            }
        }
    }
}
