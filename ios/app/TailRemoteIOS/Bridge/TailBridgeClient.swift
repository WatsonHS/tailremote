import Foundation
import Network
import TailBridge
import UIKit

@MainActor
final class TailBridgeClient: ObservableObject {
    static let shared = TailBridgeClient()

    @Published var nodeStatus: NodeStatus = .stopped
    @Published var hasSignedInBefore: Bool = false
    @Published var authURLToPresent: URL?
    @Published var discoveredHosts: [DiscoveredHost] = []
    @Published var isDiscovering: Bool = false
    @Published var discoveryError: String?

    @Published var sessionState: SessionStateEvent = .idle
    @Published var sessionStats: SessionStats = .empty
    @Published var videoSize: CGSize = .zero
    @Published var firstFrameReady: Bool = false
    @Published var remoteCursorShape: String = "default"
    @Published var activePhysicalInterface: String = ""
    @Published var wifiInterfaceAvailable: Bool = false
    @Published var cellularInterfaceAvailable: Bool = false
    @Published var smartFailoverActive: Bool = false
    @Published var linkStatusToast: String?
    @Published var pathUpgradedToDirectCount: Int = 0
    @Published var pathSustainedRelayDowngradeCount: Int = 0
    @Published var mediaStallReconnectCount: Int = 0
    @Published var logs: [String] = []

    @Published var preferences: StreamPreferences = StreamPreferences.load() {
        didSet {
            preferences.save()
            webrtcSession.setAudioMuted(!preferences.audioEnabled)
            if oldValue.directUDPBypassProxy != preferences.directUDPBypassProxy {
                let enabled = preferences.directUDPBypassProxy
                NSLog("[TailRemoteIOS] directUDPBypassProxy changed -> %@", enabled ? "ON" : "OFF")
                bridgeQueue.async {
                    tb_set_udp_direct_bypass(enabled ? 1 : 0)
                }
                if !enabled {
                    resetSmartFailoverState(revertInterface: true)
                }
            }
            if oldValue.linkPolicy != preferences.linkPolicy {
                NSLog("[TailRemoteIOS] linkPolicy changed -> %@", preferences.linkPolicy.rawValue)
                smartFailoverActive = false
                degradedWifiTicks = 0
                failoverConfirmed = false
                applyPreferredPhysicalInterface()
            }
        }
    }

    @Published var manualHosts: [SavedManualHost] = SavedManualHost.loadAll() {
        didSet {
            SavedManualHost.saveAll(manualHosts)
        }
    }

    let webrtcSession = WebRTCSessionManager()

    private final class PathMonitorState: @unchecked Sendable {
        var defaultPathSatisfied = false
        var defaultUsesWifi = false
        var defaultUsesCellular = false
        var defaultPhysicalEntries: [PhysicalInterfaceEntry] = []
        var wifiMonitorKnown = false
        var wifiMonitorSatisfied = false
        var wifiMonitorInterface: String?
        var cellularMonitorKnown = false
        var cellularMonitorSatisfied = false
        var cellularMonitorInterface: String?
        var lastLoggedSnapshot: NetworkInterfaceSnapshot?

        func snapshot() -> NetworkInterfaceSnapshot {
            NetworkInterfaceSnapshot(
                defaultPathSatisfied: defaultPathSatisfied,
                defaultUsesWifi: defaultUsesWifi,
                defaultUsesCellular: defaultUsesCellular,
                defaultPhysicalInterfaces: defaultPhysicalEntries,
                wifiMonitorKnown: wifiMonitorKnown,
                wifiMonitorSatisfied: wifiMonitorSatisfied,
                wifiMonitorInterface: wifiMonitorInterface,
                cellularMonitorKnown: cellularMonitorKnown,
                cellularMonitorSatisfied: cellularMonitorSatisfied,
                cellularMonitorInterface: cellularMonitorInterface
            )
        }
    }

    private let bridgeQueue = DispatchQueue(label: "com.tailremote.ios.bridge-calls", qos: .userInitiated, attributes: .concurrent)
    private let pathMonitor = NWPathMonitor()
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let cellularPathMonitor = NWPathMonitor(requiredInterfaceType: .cellular)
    private let pathMonitorQueue = DispatchQueue(label: "com.tailremote.ios.netmon", qos: .utility)
    private let pathMonitorState = PathMonitorState()
    private var cellularWakeConn: NWConnection?

    // Latest snapshot mirrored to @MainActor for policy re-evaluation
    private var latestNetworkSnapshot = NetworkInterfaceSnapshot(
        defaultPathSatisfied: false,
        defaultUsesWifi: false,
        defaultUsesCellular: false,
        defaultPhysicalInterfaces: [],
        wifiMonitorKnown: false,
        wifiMonitorSatisfied: false,
        wifiMonitorInterface: nil,
        cellularMonitorKnown: false,
        cellularMonitorSatisfied: false,
        cellularMonitorInterface: nil
    )

    private var detectedWifiIf: String?
    private var detectedCellularIf: String?

    // Smart Wi-Fi -> 5G failover state machine (active only during a connected session)
    private var degradedWifiTicks: Int = 0
    private var lastObservedPacketsLost: UInt64 = 0
    private var failoverStartedAt: Date = .distantPast
    private var failoverConfirmed: Bool = false
    private var preFailoverRTT: Double = 0
    private var lastFailoverRevertAt: Date = .distantPast
    private var lastICERestartAt: Date = .distantPast
    private var pathRefreshTask: Task<Void, Never>?
    private var interfaceSwitchRefreshTask: Task<Void, Never>?
    private var needsHostPathRefreshOnReturn: Bool = false

    private var initialized = false

    private static let hostnameKey = "TailRemoteIOS.NodeHostname.v1"
    private static let controlURLKey = "TailRemoteIOS.ControlURL.v1"
    private static let signedInKey = "TailRemoteIOS.HasSignedIn.v1"
    private static let cachedHostsKey = "TailRemoteIOS.CachedHosts.v1"

    var savedHostname: String {
        get {
            if let v = UserDefaults.standard.string(forKey: Self.hostnameKey), !v.isEmpty {
                return v
            }
            return Self.defaultHostname()
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.hostnameKey)
        }
    }

    var savedControlURL: String {
        get { UserDefaults.standard.string(forKey: Self.controlURLKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.controlURLKey) }
    }

    private init() {
        webrtcSession.onVideoSizeChanged = { [weak self] size in
            Task { @MainActor in
                self?.videoSize = size
            }
        }
        webrtcSession.onFirstFrameRendered = { [weak self] in
            Task { @MainActor in
                self?.firstFrameReady = true
            }
        }
        webrtcSession.onStateChanged = { [weak self] ev in
            Task { @MainActor in
                guard let self else { return }
                self.sessionState = ev
                if ev.state == "closed" || ev.state == "failed" {
                    self.firstFrameReady = false
                }
            }
        }
        webrtcSession.onStatsUpdated = { [weak self] stats in
            Task { @MainActor in
                guard let self else { return }
                self.sessionStats = stats
                self.evaluateSmartLinkFailover(stats: stats)
            }
        }
        webrtcSession.onControlEvent = { [weak self] rawJSON in
            self?.handleControlEventJSON(rawJSON)
        }
        webrtcSession.onMediaStalled = { [weak self] isHardStall in
            Task { @MainActor in
                guard let self, self.sessionState.state == "connected" else { return }
                if isHardStall {
                    self.mediaStallReconnectCount += 1
                } else {
                    // On a 5s soft media stall (e.g., after Wi-Fi <-> 5G switchover), try a
                    // zero-teardown mid-session ICE restart before falling back to 10s reconnect.
                    _ = await self.attemptMidSessionICERestart(reason: "soft-media-stall")
                }
            }
        }
        webrtcSession.onLog = { [weak self] line in
            NSLog("[TailRemoteIOS] %@", line)
            DebugLogStore.shared.write(line)
            Task { @MainActor in
                self?.appendLog(line)
            }
        }
        webrtcSession.setAudioMuted(!preferences.audioEnabled)
        let stateFile = URL(fileURLWithPath: stateDirectoryPath()).appendingPathComponent("tailscaled.state").path
        self.hasSignedInBefore = UserDefaults.standard.bool(forKey: Self.signedInKey) || FileManager.default.fileExists(atPath: stateFile)
        if let cachedData = UserDefaults.standard.data(forKey: Self.cachedHostsKey),
           let cached = try? JSONDecoder().decode([DiscoveredHost].self, from: cachedData) {
            self.discoveredHosts = cached
        }
        setupCBridge()
        tb_set_udp_direct_bypass(preferences.directUDPBypassProxy ? 1 : 0)
        startPhysicalInterfaceMonitor()
    }

    /// Tracks physical Wi-Fi (`en0`) and Cellular (`pdp_ip0`/`pdp_ip1`) interfaces reliably even when
    /// a third-party proxy VPN (`utun*`) is active, combining the default NWPathMonitor (route priority)
    /// with interface-scoped Wi-Fi and Cellular monitors so turning Wi-Fi off immediately switches UDP
    /// binding to Cellular without lingering on a stale `en0` entry.
    private func startPhysicalInterfaceMonitor() {
        let state = pathMonitorState
        let publishSnapshot: @Sendable () -> Void = { [weak self, state] in
            let snapshot = state.snapshot()
            if state.lastLoggedSnapshot != snapshot {
                state.lastLoggedSnapshot = snapshot
                let summary = String(
                    format: "[netmon] defSat=%d usesWifi=%d usesCell=%d phys=[%@] wifiMon=%d(%@) cellMon=%d(%@)",
                    snapshot.defaultPathSatisfied ? 1 : 0,
                    snapshot.defaultUsesWifi ? 1 : 0,
                    snapshot.defaultUsesCellular ? 1 : 0,
                    snapshot.defaultPhysicalInterfaces.map(\.name).joined(separator: ","),
                    snapshot.wifiMonitorSatisfied ? 1 : 0,
                    snapshot.wifiMonitorInterface ?? "nil",
                    snapshot.cellularMonitorSatisfied ? 1 : 0,
                    snapshot.cellularMonitorInterface ?? "nil"
                )
                NSLog("[TailRemoteIOS] %@", summary)
                DebugLogStore.shared.write(summary)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestNetworkSnapshot = snapshot
                self.applyPreferredPhysicalInterface()
            }
        }

        pathMonitor.pathUpdateHandler = { [state] path in
            state.defaultPathSatisfied = (path.status == .satisfied)
            state.defaultUsesWifi = path.usesInterfaceType(.wifi)
            state.defaultUsesCellular = path.usesInterfaceType(.cellular)
            state.defaultPhysicalEntries = NetworkInterfaceSnapshot.physicalEntries(from: path)
            publishSnapshot()
        }

        wifiPathMonitor.pathUpdateHandler = { [state] path in
            state.wifiMonitorKnown = true
            state.wifiMonitorSatisfied = (path.status == .satisfied)
            state.wifiMonitorInterface = path.availableInterfaces
                .first(where: { $0.type == .wifi && !NetworkInterfaceSnapshot.isIgnoredInterfaceName($0.name) })?.name
            publishSnapshot()
        }

        cellularPathMonitor.pathUpdateHandler = { [state] path in
            state.cellularMonitorKnown = true
            state.cellularMonitorSatisfied = (path.status == .satisfied)
            state.cellularMonitorInterface = path.availableInterfaces
                .first(where: { $0.type == .cellular && !NetworkInterfaceSnapshot.isIgnoredInterfaceName($0.name) })?.name
            publishSnapshot()
        }

        pathMonitor.start(queue: pathMonitorQueue)
        wifiPathMonitor.start(queue: pathMonitorQueue)
        cellularPathMonitor.start(queue: pathMonitorQueue)
    }

    private func applyPreferredPhysicalInterface() {
        let selection = PhysicalInterfaceSelector.select(
            snapshot: latestNetworkSnapshot,
            linkPolicy: preferences.linkPolicy,
            directUDPBypassProxy: preferences.directUDPBypassProxy,
            smartFailoverActive: smartFailoverActive
        )

        self.detectedWifiIf = selection.wifiInterface
        self.wifiInterfaceAvailable = selection.wifiAvailable
        self.detectedCellularIf = selection.cellularInterface
        self.cellularInterfaceAvailable = selection.cellularAvailable

        if selection.shouldClearSmartFailover {
            self.smartFailoverActive = false
            self.failoverConfirmed = false
        }

        if selection.needsCellularKeepAwake, let cell = selection.selectedInterface {
            activateCellularKeepAwake(fallbackIfName: cell)
        } else {
            releaseCellularKeepAwake()
        }

        if let chosen = selection.selectedInterface {
            pushPhysicalInterfaceToGo(chosen)
        }
    }

    private func pushPhysicalInterfaceToGo(_ ifName: String) {
        if activePhysicalInterface == ifName {
            return
        }
        let previous = activePhysicalInterface
        activePhysicalInterface = ifName
        let msg = String(
            format: "[netmon] active UDP physical interface -> %@ (wifi=%@, cell=%@, failover=%@)",
            ifName, detectedWifiIf ?? "nil", detectedCellularIf ?? "nil", smartFailoverActive ? "ON" : "OFF"
        )
        NSLog("[TailRemoteIOS] %@", msg)
        DebugLogStore.shared.write(msg)
        Self.withCStringArg(ifName) { tb_set_default_interface($0) }

        // After switching physical links (e.g. Wi-Fi en0 <-> 5G pdp_ip0), cached host badges
        // ("P2P 直连 14ms" from Wi-Fi) become stale. Re-probe host paths once tsnet finishes
        // rebinding so the host list always reflects real 5G/Wi-Fi direct vs relay status.
        if !previous.isEmpty && nodeStatus.isRunning {
            if sessionState.state == "connected" || sessionState.state == "connecting" {
                needsHostPathRefreshOnReturn = true
            } else {
                scheduleInterfaceSwitchPathRefresh()
            }
        }
    }

    private func scheduleInterfaceSwitchPathRefresh() {
        interfaceSwitchRefreshTask?.cancel()
        interfaceSwitchRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self, self.nodeStatus.isRunning else { return }
            guard self.sessionState.state != "connected", self.sessionState.state != "connecting" else {
                self.needsHostPathRefreshOnReturn = true
                return
            }
            await self.reprobeDiscoveredHostPaths()
        }
    }

    /// Lightweight re-probe of every known TailRemote host's live Direct P2P vs DERP Relay path
    /// after a network interface switch (without blocking the UI or discarding known hosts).
    func reprobeDiscoveredHostPaths() async {
        guard nodeStatus.isRunning, !discoveredHosts.isEmpty else { return }
        var updated = discoveredHosts
        var changed = false
        for idx in updated.indices where updated[idx].tailRemoteAvailable {
            let target = updated[idx].url.isEmpty ? updated[idx].tailscaleIP : updated[idx].url
            guard !target.isEmpty else { continue }
            if let info = try? await probePeerPath(hostURL: target) {
                let rtt = info.rttMs > 0 ? max(1, Int64(info.rttMs.rounded())) : updated[idx].probeLatencyMs
                let newPath = info.networkPath.isEmpty ? updated[idx].networkPath : info.networkPath
                if updated[idx].networkPath != newPath || updated[idx].probeLatencyMs != rtt {
                    updated[idx].networkPath = newPath
                    updated[idx].probeLatencyMs = rtt
                    changed = true
                    let line = String(format: "[discover] interface-switch reprobe %@ -> %@ (%lldms)", updated[idx].name, newPath, rtt)
                    NSLog("[TailRemoteIOS] %@", line)
                    DebugLogStore.shared.write(line)
                }
            }
        }
        if changed {
            discoveredHosts = updated
            if let encoded = try? JSONEncoder().encode(updated) {
                UserDefaults.standard.set(encoded, forKey: Self.cachedHostsKey)
            }
        }
    }

    /// Keeps iOS Cellular PDP context (pdp_ip0 / pdp_ip1) awake while system Wi-Fi remains connected,
    /// and resolves the exact active data SIM interface on Dual-SIM iPhones.
    private func activateCellularKeepAwake(fallbackIfName: String) {
        if cellularWakeConn != nil { return }
        let params = NWParameters.udp
        params.requiredInterfaceType = .cellular
        params.prohibitedInterfaceTypes = [.wifi, .wiredEthernet]
        let conn = NWConnection(
            host: NWEndpoint.Host("223.5.5.5"),
            port: NWEndpoint.Port(rawValue: 53)!,
            using: params
        )
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            if case .ready = state {
                let resolved = conn?.currentPath?.availableInterfaces
                    .first(where: { $0.type == .cellular && !$0.name.hasPrefix("utun") })?.name ?? fallbackIfName
                NSLog("[TailRemoteIOS] cellular PDP awake -> %@", resolved)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.detectedCellularIf = resolved
                    self.cellularInterfaceAvailable = true
                    if (self.preferences.linkPolicy == .forceCellular || self.smartFailoverActive) && self.preferences.directUDPBypassProxy {
                        // pushPhysicalInterfaceToGo already triggers a single rebind+ReSTUN when
                        // the resolved SIM interface differs from activePhysicalInterface. Do NOT
                        // unconditionally call triggerRebindAndReSTUN() here, or a 20ms later
                        // duplicate rebind tears down the freshly started DERP/Disco handshake.
                        self.pushPhysicalInterfaceToGo(resolved)
                    }
                }
            }
        }
        cellularWakeConn = conn
        conn.start(queue: pathMonitorQueue)
    }

    private func releaseCellularKeepAwake() {
        cellularWakeConn?.cancel()
        cellularWakeConn = nil
    }

    private func resetSmartFailoverState(revertInterface: Bool) {
        degradedWifiTicks = 0
        lastObservedPacketsLost = 0
        failoverConfirmed = false
        if smartFailoverActive {
            smartFailoverActive = false
            if revertInterface {
                applyPreferredPhysicalInterface()
            }
        }
    }

    private func evaluateSmartLinkFailover(stats: SessionStats) {
        guard sessionState.state == "connected",
              preferences.directUDPBypassProxy,
              preferences.linkPolicy == .autoSmart,
              stats.networkPath != "direct:usb",
              stats.networkPath != "direct:lan" else {
            degradedWifiTicks = 0
            return
        }

        let lossDelta = stats.packetsLost >= lastObservedPacketsLost ? (stats.packetsLost - lastObservedPacketsLost) : 0
        lastObservedPacketsLost = stats.packetsLost

        // Case 1: Currently on Wi-Fi — monitor for persistent DERP relay or severe lag/loss.
        if !smartFailoverActive {
            guard wifiInterfaceAvailable, cellularInterfaceAvailable, detectedCellularIf != nil else {
                degradedWifiTicks = 0
                return
            }
            if Date().timeIntervalSince(lastFailoverRevertAt) < 30 {
                return
            }
            let isDegraded = (stats.isRelay && stats.rttMs >= 120)
                || (stats.rttMs >= 180)
                || (lossDelta >= 4)
            if isDegraded {
                degradedWifiTicks += 1
                if degradedWifiTicks >= 5 {
                    degradedWifiTicks = 0
                    preFailoverRTT = stats.rttMs
                    failoverStartedAt = Date()
                    failoverConfirmed = false
                    smartFailoverActive = true
                    NSLog("[TailRemoteIOS] smart failover Wi-Fi -> 5G triggered (rtt=%.0fms, relay=%@, lossDelta=%llu)",
                          stats.rttMs, stats.isRelay ? "Y" : "N", lossDelta)
                    linkStatusToast = "Wi-Fi 走中转/卡顿，应用内自动切至 5G 优选..."
                    applyPreferredPhysicalInterface()
                }
            } else if stats.direct && (stats.rttMs == 0 || stats.rttMs < 100) && lossDelta < 2 {
                degradedWifiTicks = 0
            }
            return
        }

        // Case 2: Currently on Smart-Failover 5G — confirm P2P upgrade, or revert to Wi-Fi after 24s if no gain.
        // (12s was too short when the peer's home DERP is overseas and CallMeMaybe + Disco need several RTTs.)
        if stats.direct && (stats.rttMs == 0 || stats.rttMs < 120) {
            if !failoverConfirmed {
                failoverConfirmed = true
                NSLog("[TailRemoteIOS] smart failover 5G confirmed Direct P2P (%.0fms)", stats.rttMs)
                linkStatusToast = "已通过 5G 建立 P2P 直连（系统 Wi-Fi 保持连接）"
            }
        } else if !failoverConfirmed && Date().timeIntervalSince(failoverStartedAt) >= 24 {
            let meaningfulGain = preFailoverRTT > 0 && stats.rttMs > 0 && (preFailoverRTT - stats.rttMs) >= 50
            if meaningfulGain {
                failoverConfirmed = true
                NSLog("[TailRemoteIOS] smart failover 5G kept (RTT improved %.0f -> %.0fms)", preFailoverRTT, stats.rttMs)
            } else {
                NSLog("[TailRemoteIOS] smart failover 5G did not beat Wi-Fi (%.0f -> %.0fms); reverting to Wi-Fi",
                      preFailoverRTT, stats.rttMs)
                smartFailoverActive = false
                lastFailoverRevertAt = Date()
                linkStatusToast = "5G 未能直连，已自动切回 Wi-Fi 省流量"
                applyPreferredPhysicalInterface()
            }
        }
    }

    func triggerRebindAndReSTUN() {
        bridgeQueue.async {
            tb_rebind_and_restun()
        }
    }

    private static func defaultHostname() -> String {
        let raw = UIDevice.current.name.lowercased()
        let allowed = raw.map { ch -> Character in
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") { return ch }
            return "-"
        }
        let cleaned = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? "tailremote-ios" : "\(cleaned)-tr"
    }

    private func stateDirectoryPath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("TailBridgeState", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir.path
    }

    private func setupCBridge() {
        guard !initialized else { return }
        initialized = true

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var cbs = tb_callbacks_t()
        cbs.ctx = ctx

        cbs.on_node_status = { ctx, jsonCStr in
            guard let ctx, let jsonCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let raw = String(cString: jsonCStr)
            let data = Data(raw.utf8)
            do {
                let st = try JSONDecoder().decode(NodeStatus.self, from: data)
                NSLog("[TailRemoteIOS] on_node_status state=%@ ips=%@ err=%@", st.state, st.tailscaleIPs.joined(separator: ","), st.error ?? "")
                Task { @MainActor in
                    let becameRunning = !client.nodeStatus.isRunning && st.isRunning
                    client.nodeStatus = st
                    if st.isRunning {
                        if !client.hasSignedInBefore {
                            client.hasSignedInBefore = true
                            UserDefaults.standard.set(true, forKey: TailBridgeClient.signedInKey)
                        }
                        client.authURLToPresent = nil
                        if becameRunning {
                            // Give tsnet's initial netmap a brief moment to populate peer states,
                            // then auto-retry once if the very first cold WireGuard probe finds 0 hosts.
                            try? await Task.sleep(nanoseconds: 400_000_000)
                            await client.refreshHosts()
                            if !client.discoveredHosts.contains(where: \.tailRemoteAvailable) {
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                if client.nodeStatus.isRunning && !client.isDiscovering {
                                    await client.refreshHosts()
                                }
                            }
                        }
                    }
                }
            } catch {
                NSLog("[TailRemoteIOS] on_node_status decode failed: %@ raw=%@", error.localizedDescription, raw)
            }
        }

        cbs.on_auth_url = { ctx, urlCStr in
            guard let ctx, let urlCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let str = String(cString: urlCStr)
            if let url = URL(string: str) {
                Task { @MainActor in
                    client.authURLToPresent = url
                }
            }
        }

        cbs.on_control_event = { ctx, jsonCStr in
            guard let ctx, let jsonCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            client.handleControlEventJSON(String(cString: jsonCStr))
        }

        cbs.on_log = { ctx, logCStr in
            guard let ctx, let logCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let line = String(cString: logCStr)
            DebugLogStore.shared.write(line)
            if line.hasPrefix("[discover]") || line.hasPrefix("[session]") || line.hasPrefix("[webrtc]") || line.hasPrefix("[netns]") || line.hasPrefix("[dial]") || line.hasPrefix("[tsnet") {
                NSLog("[TailRemoteIOS] %@", line)
            }
            Task { @MainActor in
                client.appendLog(line)
            }
        }

        tb_init(cbs)
    }

    private nonisolated func handleControlEventJSON(_ raw: String) {
        let data = Data(raw.utf8)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if type == "cursor-shape", let cursor = obj["cursor"] as? String {
                self.remoteCursorShape = cursor
            } else if type == "path-upgraded-to-direct" {
                NSLog("[TailRemoteIOS] control event: path-upgraded-to-direct")
                DebugLogStore.shared.write("[ctrl] path-upgraded-to-direct")
                self.pathUpgradedToDirectCount += 1
            } else if type == "path-degraded-to-relay" {
                NSLog("[TailRemoteIOS] control event: path-degraded-to-relay")
                DebugLogStore.shared.write("[ctrl] path-degraded-to-relay")
                self.linkStatusToast = "已切换蜂窝/中转，自动降码率并尝试 5G P2P 打洞..."
                self.webrtcSession.requestKeyframe()
            } else if type == "path-live-resized" {
                let rtt = (obj["rttMs"] as? Double) ?? 0
                NSLog("[TailRemoteIOS] control event: path-live-resized (rtt=%.0fms)", rtt)
                DebugLogStore.shared.write(String(format: "[ctrl] path-live-resized rtt=%.0fms", rtt))
                self.linkStatusToast = "持续中转中，已无缝下调分辨率以保持流畅"
                self.webrtcSession.requestKeyframe()
            } else if type == "path-sustained-relay" {
                let rtt = (obj["rttMs"] as? Double) ?? 0
                NSLog("[TailRemoteIOS] control event: path-sustained-relay (rtt=%.0fms)", rtt)
                DebugLogStore.shared.write(String(format: "[ctrl] path-sustained-relay rtt=%.0fms", rtt))
                self.pathSustainedRelayDowngradeCount += 1
            } else if type == "path-restored-direct" {
                let rtt = (obj["rttMs"] as? Double) ?? 0
                let resUpdated = (obj["resolutionUpdated"] as? Bool) ?? false
                NSLog("[TailRemoteIOS] control event: path-restored-direct (rtt=%.0fms, resUpdated=%@)", rtt, resUpdated ? "Y" : "N")
                DebugLogStore.shared.write(String(format: "[ctrl] path-restored-direct rtt=%.0fms resUpdated=%@", rtt, resUpdated ? "Y" : "N"))
                let upgradeText = resUpdated ? "无缝升至高清画质" : "恢复高码率画质"
                if rtt > 0 {
                    self.linkStatusToast = "已恢复 P2P 直连（\(Int(rtt.rounded()))ms），\(upgradeText)"
                } else {
                    self.linkStatusToast = "已恢复 P2P 直连，\(upgradeText)"
                }
                self.webrtcSession.requestKeyframe()
            }
        }
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 200 {
            logs.removeFirst(logs.count - 200)
        }
    }

    private func callBridgeJSON<T: Decodable>(_ work: @escaping () -> UnsafeMutablePointer<CChar>?) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            bridgeQueue.async {
                guard let cstr = work() else {
                    cont.resume(throwing: NSError(domain: "TailBridge", code: -1, userInfo: [NSLocalizedDescriptionKey: "Empty bridge response"]))
                    return
                }
                let raw = String(cString: cstr)
                tb_free_string(cstr)
                do {
                    let env = try JSONDecoder().decode(BridgeEnvelope<T>.self, from: Data(raw.utf8))
                    if env.ok, let value = env.data {
                        cont.resume(returning: value)
                    } else {
                        let msg = env.error ?? "Unknown bridge error"
                        cont.resume(throwing: NSError(domain: "TailBridge", code: -2, userInfo: [NSLocalizedDescriptionKey: msg]))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func withCStringArg<R>(_ str: String, _ body: (UnsafeMutablePointer<CChar>) -> R) -> R {
        str.withCString { ptr in
            body(UnsafeMutablePointer(mutating: ptr))
        }
    }

    // MARK: - Tailscale Node Lifecycle

    func startNode(hostname: String? = nil, authKey: String? = nil, controlURL: String? = nil) async {
        let resolvedHost = (hostname?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? savedHostname
        let resolvedControl = (controlURL?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? savedControlURL
        savedHostname = resolvedHost
        savedControlURL = resolvedControl

        let payload = NodeConfigPayload(
            stateDir: stateDirectoryPath(),
            hostname: resolvedHost,
            authKey: authKey?.trimmingCharacters(in: .whitespacesAndNewlines),
            controlURL: resolvedControl.isEmpty ? nil : resolvedControl,
            ephemeral: false
        )
        guard let encoded = try? JSONEncoder().encode(payload),
              let jsonStr = String(data: encoded, encoding: .utf8) else { return }

        do {
            let status: NodeStatus = try await callBridgeJSON {
                Self.withCStringArg(jsonStr) { tb_node_start($0) }
            }
            // Don't regress from running if watchLoop already delivered ipn.Running before startNode returned.
            if !self.nodeStatus.isRunning || status.isRunning {
                self.nodeStatus = status
            }
        } catch {
            NSLog("[TailRemoteIOS] startNode failed: %@", error.localizedDescription)
            if !self.nodeStatus.isRunning {
                var st = self.nodeStatus
                st.state = "error"
                st.error = error.localizedDescription
                self.nodeStatus = st
            }
        }
    }

    func triggerInteractiveLogin() async {
        if nodeStatus.state == "stopped" || nodeStatus.state == "error" {
            await startNode()
        }
        do {
            let _: Bool = try await callBridgeJSON { tb_node_login_interactive() }
        } catch {
            appendLog("[ios] login error: \(error.localizedDescription)")
        }
    }

    func logoutNode() async {
        disconnectSession()
        do {
            let _: Bool = try await callBridgeJSON { tb_node_logout() }
            hasSignedInBefore = false
            UserDefaults.standard.set(false, forKey: Self.signedInKey)
            UserDefaults.standard.removeObject(forKey: Self.cachedHostsKey)
            discoveredHosts = []
            authURLToPresent = nil
            nodeStatus = .stopped
        } catch {
            appendLog("[ios] logout error: \(error.localizedDescription)")
        }
    }

    func refreshHosts() async {
        guard nodeStatus.isRunning, !isDiscovering else { return }
        isDiscovering = true
        discoveryError = nil
        defer { isDiscovering = false }

        do {
            let hosts: [DiscoveredHost] = try await callBridgeJSON { tb_discover_hosts_json() }
            discoveredHosts = hosts
            let availableCount = hosts.filter(\.tailRemoteAvailable).count
            NSLog("[TailRemoteIOS] refreshHosts done: total=%d tailremote=%d", hosts.count, availableCount)
            if !hosts.isEmpty, let encoded = try? JSONEncoder().encode(hosts) {
                UserDefaults.standard.set(encoded, forKey: Self.cachedHostsKey)
            }
            scheduleFollowUpPathRefresh(for: hosts)
        } catch {
            NSLog("[TailRemoteIOS] refreshHosts error: %@", error.localizedDescription)
            discoveryError = error.localizedDescription
        }
    }

    /// Re-checks hosts that are still on DERP relay right after cold start so newly punched
    /// Direct P2P upgrades and real RTTs appear automatically without manual pull-to-refresh.
    private func scheduleFollowUpPathRefresh(for hosts: [DiscoveredHost]) {
        pathRefreshTask?.cancel()
        let candidates = hosts.filter { $0.tailRemoteAvailable && (!$0.isDirect || $0.probeLatencyMs <= 0) }
        guard !candidates.isEmpty else { return }

        pathRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, self.nodeStatus.isRunning else { return }

            var updated = self.discoveredHosts
            var changed = false
            for cand in candidates {
                if Task.isCancelled { return }
                let target = cand.url.isEmpty ? cand.tailscaleIP : cand.url
                guard !target.isEmpty else { continue }
                if let info = try? await self.probePeerPath(hostURL: target),
                   let idx = updated.firstIndex(where: { $0.id == cand.id }) {
                    let rtt = info.rttMs > 0 ? max(1, Int64(info.rttMs.rounded())) : updated[idx].probeLatencyMs
                    let newPath = info.networkPath.isEmpty ? updated[idx].networkPath : info.networkPath
                    if updated[idx].networkPath != newPath || updated[idx].probeLatencyMs != rtt {
                        updated[idx].networkPath = newPath
                        updated[idx].probeLatencyMs = rtt
                        changed = true
                        NSLog("[TailRemoteIOS] path follow-up %@ -> %@ (%lldms)", cand.name, newPath, rtt)
                    }
                }
            }
            if changed {
                self.discoveredHosts = updated
                if let encoded = try? JSONEncoder().encode(updated) {
                    UserDefaults.standard.set(encoded, forKey: Self.cachedHostsKey)
                }
            }
        }
    }

    func probePeerPath(hostURL: String) async throws -> PeerPathInfo {
        try await callBridgeJSON {
            Self.withCStringArg(hostURL) { tb_probe_peer_path_json($0) }
        }
    }

    /// Waits briefly for tsnet to finish cold boot when a user taps a cached host right on app launch.
    func waitUntilNodeRunning(timeoutSeconds: Double = 8.0) async -> Bool {
        if nodeStatus.isRunning { return true }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !nodeStatus.isRunning && Date() < deadline {
            if nodeStatus.needsLogin || nodeStatus.state == "error" {
                return false
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nodeStatus.isRunning
    }

    func fetchHostStatus(hostURL: String) async throws -> HostStatus {
        try await callBridgeJSON {
            Self.withCStringArg(hostURL) { tb_host_status_json($0) }
        }
    }

    func wakePeer(relayHostURL: String, mac: String, broadcast: String = "") async throws {
        let _: Bool = try await callBridgeJSON {
            Self.withCStringArg(relayHostURL) { rPtr in
                Self.withCStringArg(mac) { mPtr in
                    Self.withCStringArg(broadcast) { bPtr in
                        tb_wake_peer_json(rPtr, mPtr, bPtr)
                    }
                }
            }
        }
    }

    func pullRemoteClipboard(hostURL: String) async throws -> String {
        try await callBridgeJSON {
            Self.withCStringArg(hostURL) { tb_get_clipboard_json($0) }
        }
    }

    func pushLocalClipboard(hostURL: String, text: String) async throws {
        let _: Bool = try await callBridgeJSON {
            Self.withCStringArg(hostURL) { uPtr in
                Self.withCStringArg(text) { tPtr in
                    tb_set_clipboard_json(uPtr, tPtr)
                }
            }
        }
    }

    // MARK: - WebRTC Remote Desktop Session (Google libwebrtc + Go tsnet UDP Relay)

    func connectSession(hostURL: String, displayID: String = "", switchDirection: Bool = false) async throws {
        firstFrameReady = false
        sessionStats = .empty
        sessionState = SessionStateEvent(state: "connecting", sessionID: nil, codec: nil, error: nil, errorCode: nil)
        webrtcSession.setAudioMuted(!preferences.audioEnabled)

        let matchedPeer = discoveredHosts.first(where: {
            $0.url.caseInsensitiveCompare(hostURL) == .orderedSame ||
            hostURL.localizedCaseInsensitiveContains($0.dnsName)
        })
        let isLikelyRelay = matchedPeer.map { !$0.isDirect && $0.networkPath.hasPrefix("relay:") } ?? false
        let autoResolution = preferences.resolution == .auto
        // In .auto mode, pass the full user ceiling (4K / user FPS) so Go's RelaySession can
        // start conservatively on DERP relay and still upgrade live to 4K/120fps once USB/LAN
        // or Direct P2P wins ICE.
        let dims = preferences.resolution.maxDimensions(isRelay: !autoResolution && isLikelyRelay)
        let desiredFPS = (!autoResolution && isLikelyRelay) ? min(preferences.fps, 60) : preferences.fps
        let desiredAudio = preferences.audioEnabled
        let desiredCodec = preferences.codec.rawValue
        let desiredBitrate = preferences.dataSaver ? 3 : preferences.bitrateCap.rawValue

        do {
            try await webrtcSession.connect(
                preferredCodec: desiredCodec,
                audioEnabled: desiredAudio,
                negotiateOffer: { [weak self] localOfferSDP in
                    guard let self else {
                        throw NSError(domain: "TailBridge", code: -10, userInfo: [NSLocalizedDescriptionKey: "Client deallocated"])
                    }
                    return try await self.negotiateRelayOffer(
                        NegotiateOfferPayload(
                            hostURL: hostURL,
                            offerSDP: localOfferSDP,
                            displayID: displayID,
                            fps: desiredFPS,
                            audio: desiredAudio,
                            showCursor: false,
                            codec: desiredCodec,
                            maxBitrateMbps: desiredBitrate,
                            maxWidth: dims.width,
                            maxHeight: dims.height,
                            autoResolution: autoResolution,
                            switchDirection: switchDirection
                        )
                    )
                },
                fetchRelayStats: { [weak self] in
                    guard let self else { return nil }
                    return try? await self.callBridgeJSON { tb_relay_stats_json() }
                }
            )
        } catch let bridgeErr as RelayNegotiateError {
            bridgeQueue.async { tb_relay_close_session() }
            sessionState = SessionStateEvent(
                state: "failed",
                sessionID: nil,
                codec: nil,
                error: bridgeErr.message,
                errorCode: bridgeErr.errorCode
            )
            throw bridgeErr
        } catch {
            bridgeQueue.async { tb_relay_close_session() }
            sessionState = SessionStateEvent(
                state: "failed",
                sessionID: nil,
                codec: nil,
                error: error.localizedDescription,
                errorCode: nil
            )
            throw error
        }
    }

    private struct RelayNegotiateError: LocalizedError {
        let message: String
        let errorCode: String?
        var errorDescription: String? { message }
    }

    private func negotiateRelayOffer(_ payload: NegotiateOfferPayload) async throws -> NegotiateOfferResponse {
        let encoded = try JSONEncoder().encode(payload)
        let jsonStr = String(decoding: encoded, as: UTF8.self)
        return try await withCheckedThrowingContinuation { cont in
            bridgeQueue.async {
                guard let cstr = Self.withCStringArg(jsonStr, { tb_relay_negotiate_offer_json($0) }) else {
                    cont.resume(throwing: RelayNegotiateError(message: "Empty relay negotiate response", errorCode: nil))
                    return
                }
                let raw = String(cString: cstr)
                tb_free_string(cstr)
                do {
                    let env = try JSONDecoder().decode(BridgeEnvelope<NegotiateOfferResponse>.self, from: Data(raw.utf8))
                    if env.ok, let resp = env.data {
                        cont.resume(returning: resp)
                    } else {
                        let msg = env.error ?? "Unknown relay negotiation error"
                        let code = env.data?.errorCode
                        cont.resume(throwing: RelayNegotiateError(message: msg, errorCode: code))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Attempts an in-place mid-session WebRTC ICE restart (cooldown-guarded) so Wi-Fi <-> 5G
    /// handovers or stalled paths recover without tearing down the session.
    @discardableResult
    func attemptMidSessionICERestart(reason: String) async -> Bool {
        guard sessionState.state == "connected" else { return false }
        let now = Date()
        guard now.timeIntervalSince(lastICERestartAt) >= 15.0 else { return false }
        lastICERestartAt = now
        let logMsg = "[session] attempting mid-session ICE restart (reason=\(reason))"
        NSLog("[TailRemoteIOS] %@", logMsg)
        DebugLogStore.shared.write(logMsg)
        do {
            try await webrtcSession.restartICE { [weak self] localOfferSDP in
                guard let self else {
                    throw NSError(domain: "TailBridge", code: -10, userInfo: [NSLocalizedDescriptionKey: "Client deallocated"])
                }
                return try await self.callBridgeJSON {
                    Self.withCStringArg(localOfferSDP) { tb_relay_renegotiate_offer_json($0) }
                }
            }
            return true
        } catch {
            let errMsg = "[session] mid-session ICE restart skipped/failed (\(reason)): \(error.localizedDescription)"
            NSLog("[TailRemoteIOS] %@", errMsg)
            DebugLogStore.shared.write(errMsg)
            return false
        }
    }

    func disconnectSession() {
        webrtcSession.disconnect()
        bridgeQueue.async {
            tb_relay_close_session()
        }
        firstFrameReady = false
        sessionState = .idle
        sessionStats = .empty
        resetSmartFailoverState(revertInterface: true)
        if needsHostPathRefreshOnReturn {
            needsHostPathRefreshOnReturn = false
            scheduleInterfaceSwitchPathRefresh()
        }
    }

    func setAudioMuted(_ muted: Bool) {
        webrtcSession.setAudioMuted(muted)
    }

    func recoverVideoFromBackground() {
        webrtcSession.recoverFromBackground()
    }

    nonisolated func requestKeyframe() {
        webrtcSession.requestKeyframe()
    }

    // MARK: - Low-Latency Input Forwarding (Direct to libwebrtc DataChannel, Zero CGO)

    nonisolated func sendMouseMove(x: Double, y: Double, modifiers: UInt8, dragging: Bool) {
        webrtcSession.sendMouseMove(x: x, y: y, modifiers: modifiers, dragging: dragging)
    }

    nonisolated func sendMouseButton(down: Bool, button: UInt8, x: Double, y: Double, modifiers: UInt8) {
        webrtcSession.sendMouseButton(down: down, button: button, x: x, y: y, modifiers: modifiers)
    }

    nonisolated func sendWheel(x: Double, y: Double, dx: Float, dy: Float, isPixel: Bool = true, hasCoords: Bool = true, modifiers: UInt8 = 0) {
        webrtcSession.sendWheel(x: x, y: y, dx: dx, dy: dy, isPixel: isPixel, hasCoords: hasCoords, modifiers: modifiers)
    }

    nonisolated func sendKey(down: Bool, code: String, modifiers: UInt8, isRepeat: Bool = false) {
        webrtcSession.sendKey(down: down, code: code, modifiers: modifiers, isRepeat: isRepeat)
    }

    nonisolated func sendText(_ text: String) {
        webrtcSession.sendText(text)
    }

    nonisolated func sendMagnify(phase: String, x: Double, y: Double, amount: Double) {
        webrtcSession.sendMagnify(phase: phase, x: x, y: y, amount: amount)
    }
}
