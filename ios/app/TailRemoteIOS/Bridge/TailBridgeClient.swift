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
    @Published var logs: [String] = []

    @Published var preferences: StreamPreferences = StreamPreferences.load() {
        didSet {
            preferences.save()
            audioPlayer.setMuted(!preferences.audioEnabled)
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

    let videoRenderer = VideoDecoderRenderer()
    let audioPlayer = OpusAudioPlayer()

    private let bridgeQueue = DispatchQueue(label: "com.tailremote.ios.bridge-calls", qos: .userInitiated, attributes: .concurrent)
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.tailremote.ios.netmon", qos: .utility)
    private var cellularWakeConn: NWConnection?

    private var detectedWifiIf: String?
    private var detectedCellularIf: String?

    // Smart Wi-Fi -> 5G failover state machine (active only during a connected session)
    private var degradedWifiTicks: Int = 0
    private var lastObservedPacketsLost: UInt64 = 0
    private var failoverStartedAt: Date = .distantPast
    private var failoverConfirmed: Bool = false
    private var preFailoverRTT: Double = 0
    private var lastFailoverRevertAt: Date = .distantPast
    private var pathRefreshTask: Task<Void, Never>?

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
        videoRenderer.onVideoSizeChanged = { [weak self] size in
            Task { @MainActor in
                self?.videoSize = size
            }
        }
        videoRenderer.onNeedsKeyframe = { [weak self] in
            self?.requestKeyframe()
        }
        videoRenderer.onFirstFrameRendered = { [weak self] in
            Task { @MainActor in
                self?.firstFrameReady = true
            }
        }
        audioPlayer.setMuted(!preferences.audioEnabled)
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

    /// Uses a single default NWPathMonitor (which stays accurate even when a third-party proxy
    /// utun VPN is active) to track Wi-Fi (en0) and Cellular (pdp_ip0). Never selects USB link-local
    /// wiredEthernet interfaces over Wi-Fi.
    private func startPhysicalInterfaceMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            let wifi = path.availableInterfaces.first(where: { $0.type == .wifi && !$0.name.hasPrefix("utun") })?.name
            let cell = path.availableInterfaces.first(where: { $0.type == .cellular && !$0.name.hasPrefix("utun") })?.name
            let allNames = path.availableInterfaces.map(\.name).joined(separator: ",")
            NSLog("[TailRemoteIOS] path update wifi=%@ cell=%@ (all=%@)", wifi ?? "nil", cell ?? "nil", allNames)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.detectedWifiIf = wifi
                self.wifiInterfaceAvailable = (wifi != nil)
                self.detectedCellularIf = cell
                self.cellularInterfaceAvailable = (cell != nil)
                if wifi == nil && self.smartFailoverActive {
                    self.smartFailoverActive = false
                    self.failoverConfirmed = false
                }
                self.applyPreferredPhysicalInterface()
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func applyPreferredPhysicalInterface() {
        let wantsCellular = (preferences.linkPolicy == .forceCellular || smartFailoverActive) && preferences.directUDPBypassProxy

        if wantsCellular, cellularInterfaceAvailable || detectedCellularIf != nil {
            let cellIf = detectedCellularIf ?? "pdp_ip0"
            activateCellularKeepAwake(fallbackIfName: cellIf)
            pushPhysicalInterfaceToGo(cellIf)
            return
        }

        releaseCellularKeepAwake()
        // Always prefer Wi-Fi (en0) over Cellular (pdp_ip0), and ignore USB link-local wiredEthernet.
        let chosen = detectedWifiIf ?? detectedCellularIf
        if let chosen {
            pushPhysicalInterfaceToGo(chosen)
        }
    }

    private func pushPhysicalInterfaceToGo(_ ifName: String) {
        if activePhysicalInterface == ifName {
            return
        }
        activePhysicalInterface = ifName
        NSLog("[TailRemoteIOS] active UDP physical interface -> %@ (wifi=%@, cell=%@, failover=%@)",
              ifName, detectedWifiIf ?? "nil", detectedCellularIf ?? "nil", smartFailoverActive ? "ON" : "OFF")
        Self.withCStringArg(ifName) { tb_set_default_interface($0) }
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
                        self.pushPhysicalInterfaceToGo(resolved)
                        self.triggerRebindAndReSTUN()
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
              preferences.linkPolicy == .autoSmart else {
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
            if Date().timeIntervalSince(lastFailoverRevertAt) < 60 {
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

        // Case 2: Currently on Smart-Failover 5G — confirm P2P upgrade, or revert to Wi-Fi after 12s if no gain.
        if stats.direct && (stats.rttMs == 0 || stats.rttMs < 120) {
            if !failoverConfirmed {
                failoverConfirmed = true
                NSLog("[TailRemoteIOS] smart failover 5G confirmed Direct P2P (%.0fms)", stats.rttMs)
                linkStatusToast = "已通过 5G 建立 P2P 直连（系统 Wi-Fi 保持连接）"
            }
        } else if !failoverConfirmed && Date().timeIntervalSince(failoverStartedAt) >= 12 {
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

        cbs.on_session_state = { ctx, jsonCStr in
            guard let ctx, let jsonCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let data = Data(String(cString: jsonCStr).utf8)
            if let ev = try? JSONDecoder().decode(SessionStateEvent.self, from: data) {
                Task { @MainActor in
                    client.sessionState = ev
                    if ev.state == "closed" || ev.state == "failed" {
                        client.firstFrameReady = false
                    }
                }
            }
        }

        cbs.on_session_stats = { ctx, jsonCStr in
            guard let ctx, let jsonCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let data = Data(String(cString: jsonCStr).utf8)
            if let stats = try? JSONDecoder().decode(SessionStats.self, from: data) {
                Task { @MainActor in
                    client.sessionStats = stats
                    client.evaluateSmartLinkFailover(stats: stats)
                }
            }
        }

        cbs.on_control_event = { ctx, jsonCStr in
            guard let ctx, let jsonCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let data = Data(String(cString: jsonCStr).utf8)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = obj["type"] as? String {
                Task { @MainActor in
                    if type == "cursor-shape", let cursor = obj["cursor"] as? String {
                        client.remoteCursorShape = cursor
                    } else if type == "path-upgraded-to-direct" {
                        NSLog("[TailRemoteIOS] control event: path-upgraded-to-direct")
                        client.pathUpgradedToDirectCount += 1
                    }
                }
            }
        }

        // High-frequency media callbacks bypass MainActor and go straight to dedicated decode queues!
        cbs.on_video_frame = { ctx, codec, dataPtr, length, ptsMicros, isKeyframe in
            guard let ctx, let dataPtr, length > 0 else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            client.videoRenderer.enqueueFrame(
                codecRaw: codec,
                bytes: dataPtr,
                length: Int(length),
                ptsMicros: ptsMicros,
                isKeyframe: isKeyframe != 0
            )
        }

        cbs.on_audio_frame = { ctx, dataPtr, length, _ in
            guard let ctx, let dataPtr, length > 0 else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            client.audioPlayer.enqueueOpusPacket(bytes: dataPtr, length: Int(length))
        }

        cbs.on_log = { ctx, logCStr in
            guard let ctx, let logCStr else { return }
            let client = Unmanaged<TailBridgeClient>.fromOpaque(ctx).takeUnretainedValue()
            let line = String(cString: logCStr)
            if line.hasPrefix("[discover]") || line.hasPrefix("[session]") || line.hasPrefix("[webrtc]") || line.hasPrefix("[netns]") || line.hasPrefix("[dial]") || line.hasPrefix("[tsnet") {
                NSLog("[TailRemoteIOS] %@", line)
            }
            Task { @MainActor in
                client.appendLog(line)
            }
        }

        tb_init(cbs)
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

    // MARK: - WebRTC Remote Desktop Session

    func connectSession(hostURL: String, displayID: String = "", switchDirection: Bool = false) async throws {
        videoRenderer.reset()
        firstFrameReady = false
        sessionStats = .empty
        sessionState = SessionStateEvent(state: "connecting", sessionID: nil, codec: nil, error: nil, errorCode: nil)

        if preferences.audioEnabled {
            audioPlayer.start()
        } else {
            audioPlayer.stop()
        }

        let matchedPeer = discoveredHosts.first(where: {
            $0.url.caseInsensitiveCompare(hostURL) == .orderedSame ||
            hostURL.localizedCaseInsensitiveContains($0.dnsName)
        })
        let isLikelyRelay = matchedPeer.map { !$0.isDirect && $0.networkPath.hasPrefix("relay:") } ?? false
        let dims = preferences.resolution.maxDimensions(isRelay: isLikelyRelay)

        let payload = SessionConfigPayload(
            hostURL: hostURL,
            displayID: displayID,
            fps: isLikelyRelay ? min(preferences.fps, 60) : preferences.fps,
            audio: preferences.audioEnabled,
            showCursor: false,
            codec: preferences.codec.rawValue,
            maxBitrateMbps: preferences.dataSaver ? 3 : preferences.bitrateCap.rawValue,
            maxWidth: dims.width,
            maxHeight: dims.height,
            autoResolution: preferences.resolution == .auto,
            switchDirection: switchDirection
        )
        let encoded = try JSONEncoder().encode(payload)
        let jsonStr = String(decoding: encoded, as: UTF8.self)

        let _: Bool = try await callBridgeJSON {
            Self.withCStringArg(jsonStr) { tb_session_connect($0) }
        }
    }

    func disconnectSession() {
        bridgeQueue.async {
            tb_session_disconnect()
        }
        videoRenderer.reset()
        audioPlayer.stop()
        firstFrameReady = false
        sessionState = .idle
        sessionStats = .empty
        resetSmartFailoverState(revertInterface: true)
    }

    nonisolated func requestKeyframe() {
        tb_session_request_keyframe()
    }

    // MARK: - Low-Latency Input Forwarding

    nonisolated func sendMouseMove(x: Double, y: Double, modifiers: UInt8, dragging: Bool) {
        tb_session_send_mouse_move(x, y, modifiers, dragging ? 1 : 0)
    }

    nonisolated func sendMouseButton(down: Bool, button: UInt8, x: Double, y: Double, modifiers: UInt8) {
        tb_session_send_mouse_button(down ? 1 : 0, button, x, y, modifiers)
    }

    nonisolated func sendWheel(x: Double, y: Double, dx: Float, dy: Float, isPixel: Bool = true, hasCoords: Bool = true, modifiers: UInt8 = 0) {
        tb_session_send_wheel(x, y, dx, dy, isPixel ? 1 : 0, hasCoords ? 1 : 0, modifiers)
    }

    nonisolated func sendKey(down: Bool, code: String, modifiers: UInt8, isRepeat: Bool = false) {
        Self.withCStringArg(code) { cstr in
            tb_session_send_key(down ? 1 : 0, cstr, modifiers, isRepeat ? 1 : 0)
        }
    }

    nonisolated func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        Self.withCStringArg(text) { cstr in
            tb_session_send_text(cstr)
        }
    }

    nonisolated func sendMagnify(phase: String, x: Double, y: Double, amount: Double) {
        Self.withCStringArg(phase) { cstr in
            tb_session_send_magnify(cstr, x, y, amount)
        }
    }
}
