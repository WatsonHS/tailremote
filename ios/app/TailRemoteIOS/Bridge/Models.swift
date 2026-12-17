import Foundation

struct BridgeEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

struct NodeConfigPayload: Encodable {
    let stateDir: String
    let hostname: String
    let authKey: String?
    let controlURL: String?
    let ephemeral: Bool
}

struct NodeStatus: Codable, Equatable {
    var state: String
    var tailscaleIPs: [String]
    var selfDNSName: String
    var selfName: String
    var tailnetName: String
    var loginName: String
    var authURL: String?
    var error: String?

    static let stopped = NodeStatus(
        state: "stopped",
        tailscaleIPs: [],
        selfDNSName: "",
        selfName: "",
        tailnetName: "",
        loginName: "",
        authURL: nil,
        error: nil
    )

    var primaryIP: String {
        tailscaleIPs.first ?? ""
    }

    init(
        state: String,
        tailscaleIPs: [String],
        selfDNSName: String,
        selfName: String,
        tailnetName: String,
        loginName: String,
        authURL: String?,
        error: String?
    ) {
        self.state = state
        self.tailscaleIPs = tailscaleIPs
        self.selfDNSName = selfDNSName
        self.selfName = selfName
        self.tailnetName = tailnetName
        self.loginName = loginName
        self.authURL = authURL
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped"
        self.tailscaleIPs = try c.decodeIfPresent([String].self, forKey: .tailscaleIPs) ?? []
        self.selfDNSName = try c.decodeIfPresent(String.self, forKey: .selfDNSName) ?? ""
        self.selfName = try c.decodeIfPresent(String.self, forKey: .selfName) ?? ""
        self.tailnetName = try c.decodeIfPresent(String.self, forKey: .tailnetName) ?? ""
        self.loginName = try c.decodeIfPresent(String.self, forKey: .loginName) ?? ""
        self.authURL = try c.decodeIfPresent(String.self, forKey: .authURL)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    var isRunning: Bool {
        state == "running"
    }

    var needsLogin: Bool {
        state == "needs_login" || state == "needs_machine_auth"
    }
}

struct DisplayInfo: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let primary: Bool
    let isVirtual: Bool

    var resolutionLabel: String {
        let w = pixelWidth > 0 ? pixelWidth : width
        let h = pixelHeight > 0 ? pixelHeight : height
        if refreshRate > 0 {
            return "\(w)×\(h) · \(Int(refreshRate.rounded()))Hz"
        }
        return "\(w)×\(h)"
    }
}

struct WakeablePeer: Codable, Identifiable, Equatable, Hashable {
    var id: String { "\(name)-\(mac)" }
    let name: String
    let mac: String
    let broadcast: String?
    let relayHost: String?
}

struct HostStatus: Codable, Equatable {
    let name: String
    let platform: String
    let url: String
    let connections: Int
    let displays: [DisplayInfo]
    let codecs: [String]
    let screenRecording: Bool
    let accessibility: Bool
    let wakeablePeers: [WakeablePeer]?
    let lastSessionError: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        self.url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        self.connections = try c.decodeIfPresent(Int.self, forKey: .connections) ?? 0
        self.displays = try c.decodeIfPresent([DisplayInfo].self, forKey: .displays) ?? []
        self.codecs = try c.decodeIfPresent([String].self, forKey: .codecs) ?? []
        self.screenRecording = try c.decodeIfPresent(Bool.self, forKey: .screenRecording) ?? false
        self.accessibility = try c.decodeIfPresent(Bool.self, forKey: .accessibility) ?? false
        self.wakeablePeers = try c.decodeIfPresent([WakeablePeer].self, forKey: .wakeablePeers)
        self.lastSessionError = try c.decodeIfPresent(String.self, forKey: .lastSessionError)
    }
}

struct PeerPathInfo: Codable, Equatable {
    let peerIP: String
    let direct: Bool
    let endpoint: String?
    let relay: String?
    let networkPath: String
    let rttMs: Double
}

struct DiscoveredHost: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let hostName: String
    let dnsName: String
    let os: String
    let tailscaleIP: String
    let online: Bool
    var networkPath: String
    let url: String
    let tailRemoteAvailable: Bool
    var probeLatencyMs: Int64
    let probeError: String?
    let platform: String?
    let displays: [DisplayInfo]?
    let codecs: [String]?
    let connections: Int

    var isDirect: Bool {
        networkPath == "direct" || networkPath.hasPrefix("direct:")
    }

    var pathBadge: String {
        switch networkPath {
        case "direct": return "Direct P2P"
        case "direct:usb": return "USB Direct"
        case "direct:lan": return "LAN Direct"
        case "direct:wan": return "WAN Direct"
        default: break
        }
        if networkPath.hasPrefix("relay:") {
            return "Relay \(networkPath.dropFirst("relay:".count).uppercased())"
        }
        return online ? "Online" : "Offline"
    }

    var supportsHEVC: Bool {
        codecs?.contains(where: { $0.uppercased() == "H265" || $0.uppercased() == "HEVC" }) == true
    }

    var osSymbol: String {
        switch (platform ?? os).lowercased() {
        case let s where s.contains("mac") || s.contains("darwin"):
            return "desktopcomputer"
        case let s where s.contains("win"):
            return "pc"
        case let s where s.contains("linux"):
            return "terminal"
        case let s where s.contains("ios"):
            return "iphone"
        case let s where s.contains("android"):
            return "smartphone"
        default:
            return "server.rack"
        }
    }
}

struct NegotiateOfferPayload: Encodable {
    let hostURL: String
    let offerSDP: String
    let displayID: String
    let fps: Int
    let audio: Bool
    let showCursor: Bool
    let codec: String
    let maxBitrateMbps: Int
    let maxWidth: Int
    let maxHeight: Int
    let autoResolution: Bool
    let switchDirection: Bool
}

struct NegotiateOfferResponse: Decodable {
    let sessionID: String
    let answerSDP: String
    let codec: String
    let displayID: String
    let relayLocalPort: Int
    let relayTSPort: Int
    let remoteCandidate: String
    let errorCode: String?
    let initialPath: PeerPathInfo?

    private enum CodingKeys: String, CodingKey {
        case sessionID
        case answerSDP
        case codec
        case displayID
        case relayLocalPort
        case relayTSPort
        case remoteCandidate
        case errorCode
        case initialPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID) ?? ""
        self.answerSDP = try c.decodeIfPresent(String.self, forKey: .answerSDP) ?? ""
        self.codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? ""
        self.displayID = try c.decodeIfPresent(String.self, forKey: .displayID) ?? ""
        self.relayLocalPort = try c.decodeIfPresent(Int.self, forKey: .relayLocalPort) ?? 0
        self.relayTSPort = try c.decodeIfPresent(Int.self, forKey: .relayTSPort) ?? 0
        self.remoteCandidate = try c.decodeIfPresent(String.self, forKey: .remoteCandidate) ?? ""
        self.errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        self.initialPath = try c.decodeIfPresent(PeerPathInfo.self, forKey: .initialPath)
    }
}

struct UDPRelayCountersPayload: Decodable {
    let txPackets: UInt64
    let rxPackets: UInt64
    let txBytes: UInt64
    let rxBytes: UInt64
    let txErrors: UInt64
    let rxErrors: UInt64
}

struct RelayStatsPayload: Decodable {
    let active: Bool
    let sessionID: String?
    let direct: Bool
    let networkPath: String
    let endpoint: String?
    let rttMs: Double
    let peakRttMs: Double
    let counters: UDPRelayCountersPayload
    let hostTransportBackend: String?
    let hostEncoder: String?
    let hostFecOverheadPct: Int?
    let hostFecPacketsSent: UInt64?
}

struct SessionStateEvent: Codable, Equatable {
    let state: String
    let sessionID: String?
    let codec: String?
    let error: String?
    let errorCode: String?

    static let idle = SessionStateEvent(state: "idle", sessionID: nil, codec: nil, error: nil, errorCode: nil)
}

struct SessionStats: Codable, Equatable {
    let codec: String
    let fps: Double
    let bitrateKbps: Double
    let framesReceived: UInt64
    let packetsLost: UInt64
    let rtxRecovered: UInt64
    let keyframesReceived: UInt64
    let direct: Bool
    let networkPath: String
    let endpoint: String?
    let rttMs: Double
    let iceState: String
    let connState: String
    let nackCount: UInt64
    let pliCount: UInt64
    let jitterBufferDelayMs: Double
    let hostTransportBackend: String
    let hostEncoder: String
    let hostFecOverheadPct: Int
    let hostFecPacketsSent: UInt64

    init(
        codec: String,
        fps: Double,
        bitrateKbps: Double,
        framesReceived: UInt64,
        packetsLost: UInt64,
        rtxRecovered: UInt64,
        keyframesReceived: UInt64,
        direct: Bool,
        networkPath: String,
        endpoint: String?,
        rttMs: Double,
        iceState: String,
        connState: String,
        nackCount: UInt64 = 0,
        pliCount: UInt64 = 0,
        jitterBufferDelayMs: Double = 0,
        hostTransportBackend: String = "",
        hostEncoder: String = "",
        hostFecOverheadPct: Int = 0,
        hostFecPacketsSent: UInt64 = 0
    ) {
        self.codec = codec
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.framesReceived = framesReceived
        self.packetsLost = packetsLost
        self.rtxRecovered = rtxRecovered
        self.keyframesReceived = keyframesReceived
        self.direct = direct
        self.networkPath = networkPath
        self.endpoint = endpoint
        self.rttMs = rttMs
        self.iceState = iceState
        self.connState = connState
        self.nackCount = nackCount
        self.pliCount = pliCount
        self.jitterBufferDelayMs = jitterBufferDelayMs
        self.hostTransportBackend = hostTransportBackend
        self.hostEncoder = hostEncoder
        self.hostFecOverheadPct = hostFecOverheadPct
        self.hostFecPacketsSent = hostFecPacketsSent
    }

    static let empty = SessionStats(
        codec: "",
        fps: 0,
        bitrateKbps: 0,
        framesReceived: 0,
        packetsLost: 0,
        rtxRecovered: 0,
        keyframesReceived: 0,
        direct: false,
        networkPath: "",
        endpoint: nil,
        rttMs: 0,
        iceState: "",
        connState: "",
        nackCount: 0,
        pliCount: 0,
        jitterBufferDelayMs: 0
    )

    var bitrateLabel: String {
        if bitrateKbps >= 1000 {
            return String(format: "%.1f Mbps", bitrateKbps / 1000.0)
        }
        return String(format: "%.0f kbps", bitrateKbps)
    }

    var isRelay: Bool {
        !direct && networkPath.hasPrefix("relay:")
    }

    var relayCode: String {
        guard networkPath.hasPrefix("relay:") else { return "" }
        return String(networkPath.dropFirst("relay:".count)).uppercased()
    }

    var pathPillText: String {
        let rttStr = rttMs > 0 ? " \(Int(rttMs.rounded()))ms" : ""
        if direct {
            switch networkPath {
            case "direct:usb": return "USB直连\(rttStr)"
            case "direct:lan": return "LAN直连\(rttStr)"
            case "direct:wan": return "WAN直连\(rttStr)"
            default: return "P2P\(rttStr)"
            }
        }
        if isRelay {
            return "中转 \(relayCode)\(rttStr)"
        }
        return "探测中"
    }
}

enum ResolutionPreset: String, CaseIterable, Codable, Identifiable {
    case auto = "auto"
    case uhd4k = "4k"
    case fhd1080 = "1080p"
    case hd720 = "720p"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自适应（直连 4K / 中转 1080p）"
        case .uhd4k: return "原画（最高 4K）"
        case .fhd1080: return "高清（1920×1200）"
        case .hd720: return "流畅（1280×800）"
        }
    }

    func maxDimensions(isRelay: Bool) -> (width: Int, height: Int) {
        switch self {
        case .auto:
            return isRelay ? (1920, 1200) : (3840, 2160)
        case .uhd4k:
            return (3840, 2160)
        case .fhd1080:
            return (1920, 1200)
        case .hd720:
            return (1280, 800)
        }
    }
}

enum CodecPreference: String, CaseIterable, Codable, Identifiable {
    case auto = "auto"
    case hevc = "H265"
    case h264 = "H264"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Auto (HEVC)"
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264"
        }
    }
}

enum NetworkLinkPolicy: String, CaseIterable, Codable, Identifiable {
    case autoSmart = "auto"
    case wifiFirst = "wifi"
    case forceCellular = "cellular"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .autoSmart: return "智能优选（Wi-Fi 中转/卡顿自动切 5G）"
        case .wifiFirst: return "Wi-Fi 优先（省流量）"
        case .forceCellular: return "强制 5G 蜂窝直出（不关系统 Wi-Fi）"
        }
    }
}

enum TouchInputMode: String, CaseIterable, Codable, Identifiable {
    case trackpad
    case direct

    var id: String { rawValue }
    var title: String {
        switch self {
        case .trackpad: return "触控板"
        case .direct: return "直触"
        }
    }
}

enum BitrateCapPreset: Int, CaseIterable, Codable, Identifiable {
    case auto = 0
    case mbps10 = 10
    case mbps15 = 15
    case mbps20 = 20
    case mbps30 = 30
    case mbps50 = 50

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .auto: return "自适应（局域网 50M / 5G·公网 20M）"
        case .mbps10: return "10 Mbps（高稳定）"
        case .mbps15: return "15 Mbps（均衡）"
        case .mbps20: return "20 Mbps（4K 推荐）"
        case .mbps30: return "30 Mbps（高画质）"
        case .mbps50: return "50 Mbps（不限速 / 局域网）"
        }
    }
}

struct StreamPreferences: Codable, Equatable {
    var fps: Int = 60
    var codec: CodecPreference = .auto
    var resolution: ResolutionPreset = .auto
    var bitrateCap: BitrateCapPreset = .auto
    var audioEnabled: Bool = true
    var dataSaver: Bool = false
    var touchMode: TouchInputMode = .trackpad
    var trackpadSensitivity: Double = 1.0
    var showStatsHUD: Bool = true
    var naturalScroll: Bool = true
    var autoDuoLaptopMode: Bool = true
    var directUDPBypassProxy: Bool = true
    var linkPolicy: NetworkLinkPolicy = .autoSmart

    private static let defaultsKey = "TailRemoteIOS.StreamPreferences.v2"

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        self.codec = try c.decodeIfPresent(CodecPreference.self, forKey: .codec) ?? .auto
        self.resolution = try c.decodeIfPresent(ResolutionPreset.self, forKey: .resolution) ?? .auto
        self.bitrateCap = try c.decodeIfPresent(BitrateCapPreset.self, forKey: .bitrateCap) ?? .auto
        self.audioEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        self.dataSaver = try c.decodeIfPresent(Bool.self, forKey: .dataSaver) ?? false
        self.touchMode = try c.decodeIfPresent(TouchInputMode.self, forKey: .touchMode) ?? .trackpad
        self.trackpadSensitivity = try c.decodeIfPresent(Double.self, forKey: .trackpadSensitivity) ?? 1.0
        self.showStatsHUD = try c.decodeIfPresent(Bool.self, forKey: .showStatsHUD) ?? true
        self.naturalScroll = try c.decodeIfPresent(Bool.self, forKey: .naturalScroll) ?? true
        self.autoDuoLaptopMode = try c.decodeIfPresent(Bool.self, forKey: .autoDuoLaptopMode) ?? true
        self.directUDPBypassProxy = try c.decodeIfPresent(Bool.self, forKey: .directUDPBypassProxy) ?? true
        self.linkPolicy = try c.decodeIfPresent(NetworkLinkPolicy.self, forKey: .linkPolicy) ?? .autoSmart
    }

    static func load() -> StreamPreferences {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(StreamPreferences.self, from: data) else {
            return StreamPreferences()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct SavedManualHost: Codable, Identifiable, Equatable, Hashable {
    var id: String { url }
    let name: String
    let url: String

    private static let defaultsKey = "TailRemoteIOS.SavedManualHosts.v1"

    static func loadAll() -> [SavedManualHost] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([SavedManualHost].self, from: data) else {
            return []
        }
        return decoded
    }

    static func saveAll(_ hosts: [SavedManualHost]) {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}
